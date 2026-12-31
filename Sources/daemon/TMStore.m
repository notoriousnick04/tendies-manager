#import "TMStore.h"
#import "TMUtil.h"
#import "TMZip.h"
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <sys/utsname.h>
#import <unistd.h>
#import <time.h>
#import <math.h>
#import <sqlite3.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>

NSString *const TMDaemonVersion = @"1.4.22";
NSString *const TMSocketPath = @"/var/jb/var/run/tendiesd.sock";

static NSString *const kDataDir = @"/var/mobile/Library/TendiesManager";
static NSString *const kExtensionsRel = @"Library/Application Support/PRBPosterExtensionDataStore/61/Extensions";
static NSString *const kContainersDir = @"/var/mobile/Containers/Data/Application";
static NSString *const kPBIdentifier = @"com.apple.PosterBoard";
static const NSInteger kCurrentManifestSchema = 16;
static NSString *const kScreenClassCacheName = @"device-screenclass";

static NSString *const kExtCollections = @"com.apple.WallpaperKit.CollectionsPoster";
static NSString *const kExtCollectionsModern = @"com.apple.Posters.CollectionsPosterApp";
static NSString *const kExtMercury = @"com.apple.MercuryPoster";
static NSString *const kExtMercuryModern = @"com.apple.Posters.MercuryPosterApp";
static NSString *const kExtPhotos = @"com.apple.PhotosUIPrivate.PhotosPosterProvider";

static NSString *const kMarkerDescriptorID = @"com.apple.posterkit.provider.descriptor.identifier";
static NSString *const kMarkerUserInfo = @"com.apple.posterkit.provider.contents.userInfo";
static NSString *const kMarkerSuggestion = @"com.apple.posterkit.provider.identifierURL.suggestionMetadata.plist";
static NSString *const kMarkerWallpaper = @"Wallpaper.plist";
static NSString *const kMarkerGalleryOptions = @"com.apple.posterkit.provider.contents.galleryOptions";

static const unsigned long long kMaxTendiesFileBytes = 1024ULL * 1024ULL * 1024ULL;

#pragma mark - Small helpers

static BOOL TMIsDirectory(NSString *path) {
    BOOL isDir = NO;
    return [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir] && isDir;
}

static long long TMMsSince(NSTimeInterval start) {
    return (long long)(([NSDate timeIntervalSinceReferenceDate] - start) * 1000.0);
}

static BOOL TMPathInside(NSString *path, NSString *root) {
    NSString *p = path.stringByStandardizingPath;
    NSString *r = root.stringByStandardizingPath;
    return [p isEqualToString:r] || [p hasPrefix:[r stringByAppendingString:@"/"]];
}

static BOOL TMIsSafeComponent(NSString *s) {
    if (![s isKindOfClass:NSString.class] || s.length == 0 || s.length > 255) return NO;
    if ([s isEqualToString:@"."] || [s isEqualToString:@".."]) return NO;
    if ([s containsString:@"/"] || [s containsString:@":"] || [s containsString:@"\0"]) return NO;
    return YES;
}

static BOOL TMIsSafeExtension(NSString *s) {
    if (![s isKindOfClass:NSString.class] || s.length == 0 || s.length > 200) return NO;
    if (![s containsString:@"."]) return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
                               @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"];
    return [s rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

static BOOL TMPathHasIntegerContent(NSString *content) {
    NSString *trimmed = [content stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0 || trimmed.length > 18) return NO;
    NSCharacterSet *nonDigits = [NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet;
    return [trimmed rangeOfCharacterFromSet:nonDigits].location == NSNotFound;
}

static NSString *TMLabelForExtension(NSString *ext) {
    if ([ext isEqualToString:kExtCollections] || [ext isEqualToString:kExtCollectionsModern]) return @"Collections";
    if ([ext isEqualToString:kExtMercury] || [ext isEqualToString:kExtMercuryModern]) return @"Mercury";
    if ([ext isEqualToString:kExtPhotos]) return @"Photos";
    if ([ext rangeOfString:@"Kaleidoscope"].location != NSNotFound) return @"Kaleidoscope";
    if ([ext rangeOfString:@"Unity"].location != NSNotFound) return @"Unity";
    return ext;
}

static void TMGetOwner(NSString *path, uid_t *uid, gid_t *gid) {
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) == 0) {
        *uid = st.st_uid;
        *gid = st.st_gid;
    } else {
        *uid = 501;
        *gid = 501;
    }
}

static NSString *TMExtractErrorMessage(NSError *error) {
    return error.localizedDescription ?: @"Unknown error";
}

static NSString *TMStringFromSysctl(const char *name) {
    size_t size = 0;
    if (sysctlbyname(name, NULL, &size, NULL, 0) != 0 || size == 0) return nil;
    char *buf = calloc(1, size + 1);
    if (!buf) return nil;
    NSString *value = nil;
    if (sysctlbyname(name, buf, &size, NULL, 0) == 0) {
        value = [NSString stringWithUTF8String:buf];
    }
    free(buf);
    return value;
}

static NSString *TMDeviceSummary(void) {
    struct utsname uts;
    NSString *machine = nil;
    if (uname(&uts) == 0) machine = [NSString stringWithUTF8String:uts.machine];
    NSString *hwModel = TMStringFromSysctl("hw.model");
    NSString *osVersion = TMStringFromSysctl("kern.osversion");
    NSProcessInfo *pi = NSProcessInfo.processInfo;
    NSOperatingSystemVersion v = pi.operatingSystemVersion;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (machine) [parts addObject:[@"machine=" stringByAppendingString:machine]];
    if (hwModel && ![hwModel isEqualToString:machine ?: @""]) {
        [parts addObject:[@"hw.model=" stringByAppendingString:hwModel]];
    }
    [parts addObject:[NSString stringWithFormat:@"iOS=%ld.%ld.%ld", (long)v.majorVersion, (long)v.minorVersion, (long)v.patchVersion]];
    if (osVersion) [parts addObject:[@"build=" stringByAppendingString:osVersion]];
    return [parts componentsJoinedByString:@" "];
}

/// Reads at most maxBytes from the end of a file, dropping the partial first
/// line left by the seek so the bundle starts on a clean log entry.
static NSString *TMTailFile(NSString *path, NSUInteger maxBytes) {
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    if (!attrs) return @"(log file not found)";
    if (![attrs[NSFileType] isEqualToString:NSFileTypeRegular]) return @"(not a regular file)";
    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    if (size == 0) return @"(log file is empty)";

    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!handle) return @"(log file unreadable)";
    NSData *data = nil;
    @try {
        if (size > maxBytes) [handle seekToFileOffset:size - maxBytes];
        data = [handle readDataToEndOfFile];
    } @catch (NSException *exception) {
        data = nil;
    } @finally {
        [handle closeFile];
    }
    if (!data) return @"(log read failed)";
    if (size > maxBytes) {
        const uint8_t newline = '\n';
        NSRange firstLine = [data rangeOfData:[NSData dataWithBytes:&newline length:1]
                                      options:0
                                        range:NSMakeRange(0, MIN(data.length, (NSUInteger)4096))];
        if (firstLine.location != NSNotFound) {
            data = [data subdataWithRange:NSMakeRange(NSMaxRange(firstLine), data.length - NSMaxRange(firstLine))];
        }
    }
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    return text.length ? text : @"(log decode failed)";
}

static NSString *TMDescribePlistValue(id value) {
    if (!value) return @"nil";
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value stringValue];
    return [NSString stringWithFormat:@"<%@>", NSStringFromClass([value class])];
}

/// Compact bounded plist description for diagnostic snapshots. Never walks
/// more than depth 3, 12 dictionary keys or 8 array items.
static NSString *TMSummarizePlistValue(id value, NSUInteger depth) {
    if (!value || [value isKindOfClass:NSNull.class]) return @"nil";
    if ([value isKindOfClass:NSString.class]) {
        NSString *s = (NSString *)value;
        NSString *flat = [s stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
        if (flat.length > 160) flat = [[flat substringToIndex:160] stringByAppendingString:@"…"];
        return [NSString stringWithFormat:@"\"%@\"", flat];
    }
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value stringValue];
    if ([value isKindOfClass:NSDate.class]) {
        return [NSString stringWithFormat:@"date(%@)", value];
    }
    if ([value isKindOfClass:NSData.class]) {
        return [NSString stringWithFormat:@"data(%lu)", (unsigned long)[(NSData *)value length]];
    }
    if (depth >= 3) return [NSString stringWithFormat:@"<%@>", NSStringFromClass([value class])];
    if ([value isKindOfClass:NSArray.class]) {
        NSArray *arr = value;
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        NSUInteger n = MIN(arr.count, (NSUInteger)8);
        for (NSUInteger i = 0; i < n; i++) {
            [parts addObject:TMSummarizePlistValue(arr[i], depth + 1)];
        }
        if (arr.count > n) [parts addObject:[NSString stringWithFormat:@"…+%lu", (unsigned long)(arr.count - n)]];
        return [NSString stringWithFormat:@"[%@]", [parts componentsJoinedByString:@", "]];
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = value;
        NSArray<NSString *> *keys = [[dict allKeys] sortedArrayUsingSelector:@selector(compare:)];
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        NSUInteger n = MIN(keys.count, (NSUInteger)12);
        for (NSUInteger i = 0; i < n; i++) {
            id k = keys[i];
            if (![k isKindOfClass:NSString.class]) continue;
            [parts addObject:[NSString stringWithFormat:@"%@=%@", k, TMSummarizePlistValue(dict[k], depth + 1)]];
        }
        if (keys.count > n) [parts addObject:[NSString stringWithFormat:@"…+%lu", (unsigned long)(keys.count - n)]];
        return [NSString stringWithFormat:@"{%@}", [parts componentsJoinedByString:@", "]];
    }
    return [NSString stringWithFormat:@"<%@>", NSStringFromClass([value class])];
}

static NSString *TMTrimmedRequestString(NSDictionary *request, NSString *key) {
    id value = request[key];
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *s = [(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (s.length > 240) s = [s substringToIndex:240];
    return s;
}

/// Stock WallpaperKit descriptor classes look like `414w-896h@2x~iphone`.
static BOOL TMIsValidScreenClass(NSString *s) {
    if (![s isKindOfClass:NSString.class] || s.length < 12 || s.length > 40) return NO;
    NSRange r = [s rangeOfString:@"^[0-9]{2,4}w-[0-9]{2,4}h@[0-9]x~(iphone|ipad|ipod)$"
                         options:NSRegularExpressionSearch];
    return r.location != NSNotFound;
}

static BOOL TMIsValidDeviceModel(NSString *s) {
    if (![s isKindOfClass:NSString.class] || s.length < 4 || s.length > 32) return NO;
    NSRange r = [s rangeOfString:@"^[A-Za-z]+[0-9]+,[0-9]+$" options:NSRegularExpressionSearch];
    return r.location != NSNotFound;
}

static NSRegularExpression *TMScreenClassRegex(void) {
    static NSRegularExpression *regex = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        regex = [NSRegularExpression regularExpressionWithPattern:@"[0-9]{2,4}w-[0-9]{2,4}h@[0-9]x~(?:iphone|ipad|ipod)"
                                                          options:0
                                                            error:nil];
    });
    return regex;
}

static NSArray<NSString *> *TMScreenClassesInString(NSString *s) {
    NSRegularExpression *regex = TMScreenClassRegex();
    if (!regex || s.length == 0) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSArray<NSTextCheckingResult *> *matches = [regex matchesInString:s options:0 range:NSMakeRange(0, s.length)];
    for (NSTextCheckingResult *match in matches) {
        NSString *token = [s substringWithRange:match.range];
        if (![out containsObject:token]) [out addObject:token];
    }
    return out;
}

/// Rewrites the logical screen class embedded in every string value/key of a plist.
static id TMObjectReplacingScreenClasses(id obj, NSArray<NSString *> *oldClasses, NSString *targetClass) {
    if ([obj isKindOfClass:NSString.class]) {
        NSString *s = obj;
        for (NSString *oldClass in oldClasses) {
            if ([s containsString:oldClass]) {
                s = [s stringByReplacingOccurrencesOfString:oldClass withString:targetClass];
            }
        }
        return s;
    }
    if ([obj isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = obj;
        NSMutableDictionary *out = [NSMutableDictionary dictionaryWithCapacity:dict.count];
        for (id key in dict) {
            id newKey = key;
            if ([key isKindOfClass:NSString.class]) {
                newKey = TMObjectReplacingScreenClasses(key, oldClasses, targetClass);
            }
            out[newKey] = TMObjectReplacingScreenClasses(dict[key], oldClasses, targetClass);
        }
        return out;
    }
    if ([obj isKindOfClass:NSArray.class]) {
        NSArray *array = obj;
        NSMutableArray *out = [NSMutableArray arrayWithCapacity:array.count];
        for (id item in array) [out addObject:TMObjectReplacingScreenClasses(item, oldClasses, targetClass)];
        return out;
    }
    return obj;
}

static BOOL TMWriteDataPreservingOwnership(NSData *data, NSString *path);

static BOOL TMWritePlistPreservingOwnership(id plist, NSString *path, NSPropertyListFormat format) {
    NSError *err = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                              format:format
                                                             options:0
                                                               error:&err];
    if (!data) {
        data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                          format:NSPropertyListBinaryFormat_v1_0
                                                         options:0
                                                           error:&err];
    }
    if (!data) {
        NSLog(@"[tendiesd] could not serialize %@: %@", path, err);
        return NO;
    }
    return TMWriteDataPreservingOwnership(data, path);
}

static id TMReadPlistWithFormat(NSString *path, NSPropertyListFormat *format) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    NSError *err = nil;
    id obj = [NSPropertyListSerialization propertyListWithData:data
                                                       options:NSPropertyListImmutable
                                                        format:format
                                                         error:&err];
    return err ? nil : obj;
}

static void TMAddScreenClassesFromObject(id obj, NSMutableArray<NSString *> *out) {
    if ([obj isKindOfClass:NSString.class]) {
        for (NSString *token in TMScreenClassesInString(obj)) {
            if (![out containsObject:token]) [out addObject:token];
        }
    } else if ([obj isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = obj;
        for (id key in dict) {
            TMAddScreenClassesFromObject(key, out);
            TMAddScreenClassesFromObject(dict[key], out);
        }
    } else if ([obj isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)obj) TMAddScreenClassesFromObject(item, out);
    }
}

static BOOL TMPlistCandidate(NSString *path) {
    NSString *name = path.lastPathComponent;
    return [name isEqualToString:kMarkerUserInfo] ||
           [name isEqualToString:kMarkerWallpaper] ||
           [name hasSuffix:@".plist"];
}

static NSDictionary<NSString *, NSString *> *TMModelScreenClassMap(void) {
    static NSDictionary<NSString *, NSString *> *map = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            // iPhone X / XS / XR / 11 generation
            @"iPhone10,3": @"375w-812h@3x~iphone",
            @"iPhone10,6": @"375w-812h@3x~iphone",
            @"iPhone11,2": @"375w-812h@3x~iphone",
            @"iPhone11,4": @"414w-896h@3x~iphone",
            @"iPhone11,6": @"414w-896h@3x~iphone",
            @"iPhone11,8": @"414w-896h@2x~iphone",
            @"iPhone12,1": @"414w-896h@2x~iphone",
            @"iPhone12,3": @"375w-812h@3x~iphone",
            @"iPhone12,5": @"414w-896h@3x~iphone",
            @"iPhone12,8": @"375w-667h@2x~iphone",
            // iPhone 12 / 13 / SE 3
            @"iPhone13,1": @"375w-812h@3x~iphone",
            @"iPhone13,2": @"390w-844h@3x~iphone",
            @"iPhone13,3": @"390w-844h@3x~iphone",
            @"iPhone13,4": @"428w-926h@3x~iphone",
            @"iPhone14,2": @"390w-844h@3x~iphone",
            @"iPhone14,3": @"428w-926h@3x~iphone",
            @"iPhone14,4": @"375w-812h@3x~iphone",
            @"iPhone14,5": @"390w-844h@3x~iphone",
            @"iPhone14,6": @"375w-667h@2x~iphone",
            // iPhone 14 / 15 / 16
            @"iPhone14,7": @"390w-844h@3x~iphone",
            @"iPhone14,8": @"428w-926h@3x~iphone",
            @"iPhone15,2": @"393w-852h@3x~iphone",
            @"iPhone15,3": @"430w-932h@3x~iphone",
            @"iPhone15,4": @"393w-852h@3x~iphone",
            @"iPhone15,5": @"430w-932h@3x~iphone",
            @"iPhone16,1": @"393w-852h@3x~iphone",
            @"iPhone16,2": @"430w-932h@3x~iphone",
            @"iPhone17,1": @"402w-874h@3x~iphone",
            @"iPhone17,2": @"440w-956h@3x~iphone",
            @"iPhone17,3": @"393w-852h@3x~iphone",
            @"iPhone17,4": @"430w-932h@3x~iphone",
            @"iPhone17,5": @"390w-844h@3x~iphone",
            // iPad classes
            @"iPad8,1": @"820w-1180h@2x~ipad",
            @"iPad8,9": @"820w-1180h@2x~ipad",
            @"iPad8,11": @"1024w-1366h@2x~ipad",
            @"iPad11,1": @"744w-1133h@2x~ipad",
            @"iPad11,3": @"820w-1180h@2x~ipad",
            @"iPad11,6": @"810w-1080h@2x~ipad",
            @"iPad11,7": @"810w-1080h@2x~ipad",
            @"iPad13,1": @"820w-1180h@2x~ipad",
            @"iPad13,4": @"1024w-1366h@2x~ipad",
            @"iPad13,8": @"1024w-1366h@2x~ipad",
            @"iPad13,16": @"820w-1180h@2x~ipad",
            @"iPad14,8": @"820w-1180h@2x~ipad",
            @"iPad16,3": @"834w-1210h@2x~ipad",
            @"iPad16,5": @"1032w-1376h@2x~ipad"
        };
    });
    return map;
}

#pragma mark - Store

static BOOL TMFolderLooksLikeCollectionsDescriptor(NSString *folder) {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL hasWallpaper = NO;
    BOOL hasPhotosModel = NO;
    NSUInteger scanned = 0;
    NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:folder];
    for (NSString *rel in en) {
        if (++scanned > 20000) break;
        NSString *name = rel.lastPathComponent;
        if ([name isEqualToString:kMarkerWallpaper]) hasWallpaper = YES;
        if ([name isEqualToString:@"DescriptorModel.plist"]) {
            hasPhotosModel = YES;
            [en skipDescendants];
        }
    }
    return hasWallpaper && !hasPhotosModel;
}

#pragma mark - Wallpaper shape helpers

static NSArray<NSString *> *TMWallpaperTypeStrings(NSDictionary *wallpaper) {
    NSMutableArray<NSString *> *types = [NSMutableArray array];
    id assets = wallpaper[@"assets"];
    if (![assets isKindOfClass:NSDictionary.class]) return types;
    for (id groupKey in (NSDictionary *)assets) {
        id group = ((NSDictionary *)assets)[groupKey];
        if (![group isKindOfClass:NSDictionary.class]) continue;
        for (id variantKey in (NSDictionary *)group) {
            id variant = ((NSDictionary *)group)[variantKey];
            if (![variant isKindOfClass:NSDictionary.class]) continue;
            id type = ((NSDictionary *)variant)[@"type"];
            if ([type isKindOfClass:NSString.class] && ![types containsObject:type]) [types addObject:type];
        }
    }
    return types;
}

static BOOL TMIsStockLiveOrStillWallpaper(NSDictionary *wallpaper) {
    NSArray<NSString *> *types = TMWallpaperTypeStrings(wallpaper);
    if (types.count == 0) return NO;
    for (NSString *type in types) {
        if (![type isEqualToString:@"Live"] && ![type isEqualToString:@"Still"]) return NO;
    }
    return YES;
}

static BOOL TMIsModernWallpaperShape(NSDictionary *wallpaper) {
    id version = wallpaper[@"version"];
    if ([version isKindOfClass:NSNumber.class] && [(NSNumber *)version integerValue] >= 6) return YES;
    id family = wallpaper[@"family"];
    if ([family isKindOfClass:NSString.class]) {
        NSString *lower = [(NSString *)family lowercaseString];
        if ([lower isEqualToString:@"marble"] || [lower isEqualToString:@"lavender"]) return YES;
    }
    return [TMWallpaperTypeStrings(wallpaper) containsObject:@"ParameterizedCA"];
}

static BOOL TMParseLogicalScreenClass(NSString *screenClass, double *width, double *height) {
    if (![screenClass isKindOfClass:NSString.class] || screenClass.length == 0) return NO;
    NSRange wr = [screenClass rangeOfString:@"w-"];
    NSRange hr = [screenClass rangeOfString:@"h@"];
    if (wr.location == NSNotFound || hr.location == NSNotFound || hr.location <= NSMaxRange(wr)) return NO;
    NSString *w = [screenClass substringToIndex:wr.location];
    NSString *h = [screenClass substringWithRange:NSMakeRange(NSMaxRange(wr), hr.location - NSMaxRange(wr))];
    if (!TMPathHasIntegerContent(w) || !TMPathHasIntegerContent(h)) return NO;
    double wv = w.doubleValue;
    double hv = h.doubleValue;
    if (wv < 100.0 || hv < 100.0 || wv > 3000.0 || hv > 4000.0) return NO;
    if (width) *width = wv;
    if (height) *height = hv;
    return YES;
}

static BOOL TMReadCARootBounds(NSString *mainCamlPath, double *width, double *height) {
    NSData *data = [NSData dataWithContentsOfFile:mainCamlPath];
    if (!data) return NO;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    if (text.length == 0) return NO;
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"<CALayer\\b[^>]*\\bbounds=\"([^\"]+)\""
                                                                            options:0
                                                                              error:nil];
    NSTextCheckingResult *match = [regex firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    if (!match) return NO;
    NSString *bounds = [text substringWithRange:[match rangeAtIndex:1]];
    NSArray<NSString *> *raw = [bounds componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *part in raw) {
        if (part.length) [parts addObject:part];
    }
    if (parts.count < 4) return NO;
    double w = parts[2].doubleValue;
    double h = parts[3].doubleValue;
    if (w < 1.0 || h < 1.0 || w > 20000.0 || h > 20000.0) return NO;
    if (width) *width = w;
    if (height) *height = h;
    return YES;
}

static NSDictionary *TMFullCAIndexPlist(double width, double height, BOOL hasAssetManifest) {
    NSMutableDictionary *dict = [@{
        @"documentHeight": @(height),
        @"documentResizesToView": @NO,
        @"documentWidth": @(width),
        @"dynamicGuidesEnabled": @YES,
        @"geometryFlipped": @NO,
        @"guidesEnabled": @YES,
        @"interactiveMouseEventsEnabled": @YES,
        @"interactiveShowsCursor": @YES,
        @"interactiveTouchEventsEnabled": @NO,
        @"loopEnd": @(INFINITY),
        @"loopStart": @0.0,
        @"loopingEnabled": @YES,
        @"multitouchDisablesMouse": @NO,
        @"multitouchEnabled": @NO,
        @"plugins": @[],
        @"presentationMouseEventsEnabled": @YES,
        @"presentationShowsCursor": @YES,
        @"presentationTouchEventsEnabled": @NO,
        @"rootDocument": @"main.caml",
        @"savesWindowFrame": @NO,
        @"scalesToFitInPlayer": @YES,
        @"showsTouches": @YES,
        @"snappingEnabled": @YES,
        @"timelineMarkers": @"[(null)]",
        @"touchesColor": @"1 1 0 0.8",
        @"unitsInPixelsInPlayer": @NO
    } mutableCopy];
    if (hasAssetManifest) dict[@"assetManifest"] = @"assetManifest.caml";
    return dict;
}

static NSDictionary *TMDefaultProminentColor(void) {
    return @{ @"dark": @"#000000", @"default": @"#FFFFFF" };
}

static NSString *const TMStandardStatesXML =
    @"    <states>\n"
    @"      <LKState name=\"Locked\">\n"
    @"        <elements/>\n"
    @"      </LKState>\n"
    @"      <LKState name=\"Unlock\">\n"
    @"        <elements/>\n"
    @"      </LKState>\n"
    @"      <LKState name=\"Sleep\">\n"
    @"        <elements/>\n"
    @"      </LKState>\n"
    @"    </states>\n";

static NSString *const TMStandardTransitionsXML =
    @"    <stateTransitions>\n"
    @"      <LKStateTransition fromState=\"*\" toState=\"Unlock\">\n"
    @"        <elements/>\n"
    @"      </LKStateTransition>\n"
    @"      <LKStateTransition fromState=\"Unlock\" toState=\"*\">\n"
    @"        <elements/>\n"
    @"      </LKStateTransition>\n"
    @"      <LKStateTransition fromState=\"*\" toState=\"Locked\">\n"
    @"        <elements/>\n"
    @"      </LKStateTransition>\n"
    @"      <LKStateTransition fromState=\"Locked\" toState=\"*\">\n"
    @"        <elements/>\n"
    @"      </LKStateTransition>\n"
    @"      <LKStateTransition fromState=\"*\" toState=\"Sleep\">\n"
    @"        <elements/>\n"
    @"      </LKStateTransition>\n"
    @"      <LKStateTransition fromState=\"Sleep\" toState=\"*\">\n"
    @"        <elements/>\n"
    @"      </LKStateTransition>\n"
    @"    </stateTransitions>\n";

// PosterBoard on iOS 18 expects every LayeredAnimation plane to ship the
// standard Locked/Unlock/Sleep state blocks even when the animation has no
// state-dependent property changes.
static BOOL TMEnsureStandardStatesInMainCAMLPreservingOwnership(NSString *mainPath, BOOL *changed) {
    NSData *data = [NSData dataWithContentsOfFile:mainPath];
    if (!data) return YES;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    if (text.length == 0) return YES;

    BOOL missingStates = [text rangeOfString:@"<states"].location == NSNotFound;
    BOOL missingTransitions = [text rangeOfString:@"<stateTransitions"].location == NSNotFound;
    if (!missingStates && !missingTransitions) return YES;

    NSRange closeRange = [text rangeOfString:@"</CALayer>" options:NSBackwardsSearch];
    if (closeRange.location == NSNotFound) return YES;
    NSMutableString *insertion = [NSMutableString string];
    if (missingStates) [insertion appendString:TMStandardStatesXML];
    if (missingTransitions) [insertion appendString:TMStandardTransitionsXML];
    NSMutableString *updated = [text mutableCopy];
    [updated insertString:insertion atIndex:closeRange.location];
    if (!TMWriteDataPreservingOwnership([updated dataUsingEncoding:NSUTF8StringEncoding], mainPath)) return NO;
    if (changed) *changed = YES;
    return YES;
}

// iOS 26 pack descriptors can carry Liquid Glass backdrop layers
// (CABackdropLayer + CASDFLayer/CASDFElementLayer/CASDFGlassDisplacementEffect).
// iOS 18 WallpaperKit traps EXC_BREAKPOINT on those nodes when CollectionsPoster
// tries to preview them. Strip the whole subtree and every state/transition
// reference into it; the wallpaper renders as a plain layered animation.
static NSString *TMLiquidGlassNodePattern(void) {
    return @"<CABackdropLayer\\b[^>]*>.*?</CABackdropLayer>"
           @"|<CASDFLayer\\b[^>]*>.*?</CASDFLayer>"
           @"|<CASDFElementLayer\\b[^>]*/>|<CASDFElementLayer\\b[^>]*>.*?</CASDFElementLayer>"
           @"|<CAFilter\\b[^>]*filter=\"displacementMap\"[^>]*/>"
           @"|<effect\\b[^>]*type=\"CASDFGlassDisplacementEffect\"[^>]*/>";
}

static BOOL TMStripLiquidGlassFromMainCAMLPreservingOwnership(NSString *mainPath, BOOL *changed) {
    NSData *data = [NSData dataWithContentsOfFile:mainPath];
    if (!data || data.length > 32u * 1024u * 1024u) return YES;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    if (text.length == 0) return YES;

    BOOL hasGlassMarker = [text rangeOfString:@"<CABackdropLayer"].location != NSNotFound ||
                          [text rangeOfString:@"<CASDFLayer"].location != NSNotFound ||
                          [text rangeOfString:@"<CASDFElementLayer"].location != NSNotFound ||
                          [text rangeOfString:@"displacementMap"].location != NSNotFound ||
                          [text rangeOfString:@"CASDFGlassDisplacementEffect"].location != NSNotFound;
    BOOL hasModules = [text rangeOfString:@"<modules/>"].location != NSNotFound;
    if (!hasGlassMarker && !hasModules) return YES;

    NSMutableArray<NSValue *> *cutRanges = [NSMutableArray array];
    NSRegularExpressionOptions dotall = NSRegularExpressionDotMatchesLineSeparators;
    if (hasGlassMarker) {
        NSRegularExpression *nodeRegex = [NSRegularExpression regularExpressionWithPattern:TMLiquidGlassNodePattern()
                                                                                   options:dotall error:nil];
        if (!nodeRegex) return YES;

        // Collect IDs declared by glass nodes before removing them so their
        // state entries are removed with the subtree.
        NSMutableSet<NSString *> *glassIDs = [NSMutableSet set];
        NSRegularExpression *idRegex = [NSRegularExpression regularExpressionWithPattern:@"\\bid=\"([^\"]+)\"" options:0 error:nil];
        NSArray<NSTextCheckingResult *> *nodeMatches = [nodeRegex matchesInString:text options:0 range:NSMakeRange(0, text.length)];
        for (NSTextCheckingResult *m in nodeMatches) {
            NSString *node = [text substringWithRange:m.range];
            for (NSTextCheckingResult *idm in [idRegex matchesInString:node options:0 range:NSMakeRange(0, node.length)]) {
                NSString *ident = [node substringWithRange:[idm rangeAtIndex:1]];
                if (ident.length) [glassIDs addObject:ident];
            }
            NSRange lineStart = [text lineRangeForRange:NSMakeRange(m.range.location, 0)];
            NSRange lineEnd = [text lineRangeForRange:NSMakeRange(NSMaxRange(m.range) - 1, 0)];
            NSRange cut = NSMakeRange(lineStart.location, NSMaxRange(lineEnd) - lineStart.location);
            if (cut.length <= text.length) [cutRanges addObject:[NSValue valueWithRange:cut]];
        }

        if (glassIDs.count > 0) {
            NSString *statePattern = @"<LKStateSetValue\\b[^>]*targetId=\"([^\"]+)\"[^>]*>.*?</LKStateSetValue>";
            NSRegularExpression *stateRegex = [NSRegularExpression regularExpressionWithPattern:statePattern options:dotall error:nil];
            for (NSTextCheckingResult *m in [stateRegex matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
                NSString *target = [text substringWithRange:[m rangeAtIndex:1]];
                if (![glassIDs containsObject:target]) continue;
                NSRange lineStart = [text lineRangeForRange:NSMakeRange(m.range.location, 0)];
                NSRange lineEnd = [text lineRangeForRange:NSMakeRange(NSMaxRange(m.range) - 1, 0)];
                NSRange cut = NSMakeRange(lineStart.location, NSMaxRange(lineEnd) - lineStart.location);
                if (cut.length <= text.length) [cutRanges addObject:[NSValue valueWithRange:cut]];
            }
        }
    }

    // Build the result in one pass instead of repeated in-place deletions;
    // the daemon runs under a tight jetsam limit on large CAML documents.
    NSMutableString *updated = [NSMutableString stringWithCapacity:text.length];
    NSUInteger cursor = 0;
    NSArray<NSValue *> *ordered = [cutRanges sortedArrayUsingComparator:^NSComparisonResult(NSValue *a, NSValue *b) {
        NSUInteger al = a.rangeValue.location, bl = b.rangeValue.location;
        if (al < bl) return NSOrderedAscending;
        if (al > bl) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    for (NSValue *v in ordered) {
        NSRange r = v.rangeValue;
        if (r.location < cursor) {
            NSUInteger end = MAX(cursor, NSMaxRange(r));
            if (end > text.length) end = text.length;
            cursor = end;
            continue;
        }
        if (r.location > text.length) break;
        NSUInteger end = MIN(NSMaxRange(r), text.length);
        [updated appendString:[text substringWithRange:NSMakeRange(cursor, r.location - cursor)]];
        cursor = end;
    }
    if (cursor < text.length) [updated appendString:[text substringWithRange:NSMakeRange(cursor, text.length - cursor)]];

    // Empty <modules/> is another unsupported iOS 26 document section.
    if ([updated rangeOfString:@"<modules/>"].location != NSNotFound) {
        [updated replaceOccurrencesOfString:@"    <modules/>\n" withString:@"" options:0 range:NSMakeRange(0, updated.length)];
        [updated replaceOccurrencesOfString:@"<modules/>" withString:@"" options:0 range:NSMakeRange(0, updated.length)];
    }

    if ([updated isEqualToString:text]) return YES;
    @autoreleasepool {
        if (!TMWriteDataPreservingOwnership([updated dataUsingEncoding:NSUTF8StringEncoding], mainPath)) return NO;
    }
    if (changed) *changed = YES;
    return YES;
}

static NSUInteger TMTagEnd(NSString *text, NSUInteger lt, NSUInteger limit) {
    BOOL inSingle = NO, inDouble = NO;
    for (NSUInteger i = lt + 1; i < limit; i++) {
        unichar c = [text characterAtIndex:i];
        if (c == '\'' && !inDouble) inSingle = !inSingle;
        else if (c == '"' && !inSingle) inDouble = !inDouble;
        else if (c == '>' && !inSingle && !inDouble) return i;
    }
    return NSNotFound;
}

// Finds the byte range of the next <CALayer .../> or <CALayer ...>...</CALayer>
// element at or after start, tracking nested CALayer depth.
static NSRange TMNextCALayerNode(NSString *text, NSUInteger start) {
    NSUInteger len = text.length;
    NSUInteger scan = start;
    NSRange open = [text rangeOfString:@"<CALayer" options:0 range:NSMakeRange(scan, len - scan)];
    if (open.location == NSNotFound) return NSMakeRange(NSNotFound, 0);
    NSUInteger nameEnd = NSMaxRange(open);
    if (nameEnd < len) {
        unichar c = [text characterAtIndex:nameEnd];
        if (!(c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '>' || c == '/'))
            return TMNextCALayerNode(text, nameEnd);
    }
    NSUInteger tagEnd = TMTagEnd(text, open.location, len);
    if (tagEnd == NSNotFound) return NSMakeRange(NSNotFound, 0);
    NSUInteger p = tagEnd;
    while (p > open.location && ([text characterAtIndex:p - 1] == ' ' || [text characterAtIndex:p - 1] == '\t' ||
                                 [text characterAtIndex:p - 1] == '\n' || [text characterAtIndex:p - 1] == '\r')) p--;
    if (p > open.location && [text characterAtIndex:p - 1] == '/') {
        return NSMakeRange(open.location, tagEnd - open.location + 1);
    }
    NSInteger depth = 1;
    NSUInteger cursor = tagEnd + 1;
    while (depth > 0 && cursor < len) {
        NSRange nextOpen = [text rangeOfString:@"<CALayer" options:0 range:NSMakeRange(cursor, len - cursor)];
        NSRange nextClose = [text rangeOfString:@"</CALayer>" options:0 range:NSMakeRange(cursor, len - cursor)];
        if (nextClose.location == NSNotFound) return NSMakeRange(NSNotFound, 0);
        BOOL openFirst = nextOpen.location != NSNotFound && nextOpen.location < nextClose.location;
        if (openFirst) {
            NSUInteger oe = NSMaxRange(nextOpen);
            BOOL valid = oe < len;
            if (valid) {
                unichar c = [text characterAtIndex:oe];
                valid = (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '>' || c == '/');
            }
            if (valid) {
                NSUInteger nestedTagEnd = TMTagEnd(text, nextOpen.location, len);
                if (nestedTagEnd == NSNotFound) return NSMakeRange(NSNotFound, 0);
                NSUInteger q = nestedTagEnd;
                while (q > nextOpen.location && ([text characterAtIndex:q - 1] == ' ' || [text characterAtIndex:q - 1] == '\t' ||
                                                 [text characterAtIndex:q - 1] == '\n' || [text characterAtIndex:q - 1] == '\r')) q--;
                BOOL nestedSelfClosing = q > nextOpen.location && [text characterAtIndex:q - 1] == '/';
                if (!nestedSelfClosing) depth++;
                cursor = nestedTagEnd + 1;
            } else {
                cursor = oe;
            }
        } else {
            depth--;
            cursor = NSMaxRange(nextClose);
            if (depth == 0) return NSMakeRange(open.location, cursor - open.location);
        }
    }
    return NSMakeRange(NSNotFound, 0);
}

static NSDictionary<NSString *, NSString *> *TMXMLAttributes(NSString *tag) {
    NSMutableDictionary<NSString *, NSString *> *attrs = [NSMutableDictionary dictionary];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"([A-Za-z0-9_.:-]+)=\"([^\"]*)\"" options:0 error:nil];
    for (NSTextCheckingResult *m in [re matchesInString:tag options:0 range:NSMakeRange(0, tag.length)]) {
        if (m.numberOfRanges < 3) continue;
        NSString *key = [tag substringWithRange:[m rangeAtIndex:1]];
        NSString *val = [tag substringWithRange:[m rangeAtIndex:2]];
        attrs[key] = val;
    }
    return attrs;
}

static NSArray<NSString *> *TMNumericComponents(NSString *value) {
    if (!value.length) return @[];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *p in [value componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]) {
        if (p.length) [parts addObject:p];
    }
    return parts;
}

/// Samples an image's alpha channel at a bounded resolution. Returns YES only
/// when at least 99.5% of the sampled pixels are effectively opaque.
static BOOL TMImageIsFullyOpaque(NSString *path) {
    if (!path.length) return NO;
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return NO;
    if (st.st_size <= 0 || (unsigned long long)st.st_size > 64ULL * 1024ULL * 1024ULL) return NO;
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!src) return NO;
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    if (!img) return NO;
    size_t ow = CGImageGetWidth(img), oh = CGImageGetHeight(img);
    if (ow == 0 || oh == 0) { CGImageRelease(img); return NO; }
    const size_t maxSide = 160;
    double scale = MIN(1.0, (double)maxSide / (double)MAX(ow, oh));
    size_t w = MAX((size_t)1, (size_t)llround((double)ow * scale));
    size_t h = MAX((size_t)1, (size_t)llround((double)oh * scale));
    uint8_t *pixels = calloc(w * h, 4);
    if (!pixels) { CGImageRelease(img); return NO; }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(pixels, w, h, 8, w * 4, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) { free(pixels); CGImageRelease(img); return NO; }
    CGContextSetBlendMode(ctx, kCGBlendModeCopy);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img);
    CGContextRelease(ctx);
    CGImageRelease(img);
    NSUInteger total = w * h, transparent = 0;
    for (NSUInteger i = 0; i < total; i++) {
        if (pixels[i * 4 + 3] < 250) transparent++;
    }
    free(pixels);
    return total > 0 && transparent * 200 <= total;
}

static BOOL TMResolveCAAssetSource(NSString *src, NSString *caDir, NSString **outPath) {
    if (!src.length || [src hasPrefix:@"/"] || [src containsString:@".."] || [src containsString:@"\\"]) return NO;
    NSString *path = [caDir stringByAppendingPathComponent:src];
    if (!TMPathInside(path, caDir)) return NO;
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return NO;
    if (outPath) *outPath = path;
    return YES;
}

static BOOL TMCopyAssetPreservingOwnership(NSString *src, NSString *dst, NSString *destCADir) {
    struct stat st;
    if (stat(src.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return NO;
    if (st.st_size <= 0 || (unsigned long long)st.st_size > 64ULL * 1024ULL * 1024ULL) return NO;
    NSData *data = [NSData dataWithContentsOfFile:src options:NSDataReadingMappedIfSafe error:nil];
    if (!data || data.length > 64ULL * 1024ULL * 1024ULL) return NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *parent = dst.stringByDeletingLastPathComponent;
    BOOL parentExisted = TMIsDirectory(parent);
    if (![fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:nil]) return NO;
    if (!parentExisted) {
        struct stat caSt;
        if (stat(destCADir.fileSystemRepresentation, &caSt) == 0) {
            chown(parent.fileSystemRepresentation, caSt.st_uid, caSt.st_gid);
            chmod(parent.fileSystemRepresentation, caSt.st_mode & 07777);
        }
    }
    if (![data writeToFile:dst options:NSDataWritingAtomic error:nil]) return NO;
    chown(dst.fileSystemRepresentation, st.st_uid, st.st_gid);
    chmod(dst.fileSystemRepresentation, st.st_mode & 07777);
    return YES;
}

#pragma mark - ParameterizedCA / CAPlayground backporter

// iOS 26 Marble/Lavender packs carry a <style> block with wallpaperPropertyGroups
// and wallpaperParallaxGroups and a single CAPlayground layer tree. iOS 18 has no
// ParameterizedCA parser, so bake those groups into classic LayeredAnimation
// Locked/Unlock/Sleep states and move the FLOATING subtree into its own plane.

static NSString *TMTrimmedNumber(double v) {
    if (!isfinite(v)) v = 0;
    NSString *s = [NSString stringWithFormat:@"%.6f", v];
    while ([s hasSuffix:@"0"]) s = [s substringToIndex:s.length - 1];
    if ([s hasSuffix:@"."]) s = [s substringToIndex:s.length - 1];
    if (!s.length || [s isEqualToString:@"-0"]) s = @"0";
    return s;
}

static NSArray<NSString *> *TMNSDictionaryBlocksInSection(NSString *text, NSString *section) {
    NSString *openNeedle = [NSString stringWithFormat:@"<%@", section];
    NSRange open = [text rangeOfString:openNeedle];
    if (open.location == NSNotFound) return @[];
    NSRange openEnd = [text rangeOfString:@">" options:0 range:NSMakeRange(open.location, text.length - open.location)];
    if (openEnd.location == NSNotFound) return @[];
    NSString *closeNeedle = [NSString stringWithFormat:@"</%@>", section];
    NSRange close = [text rangeOfString:closeNeedle options:0
                                  range:NSMakeRange(NSMaxRange(openEnd), text.length - NSMaxRange(openEnd))];
    if (close.location == NSNotFound) return @[];
    NSString *body = [text substringWithRange:NSMakeRange(NSMaxRange(openEnd), close.location - NSMaxRange(openEnd))];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"<NSDictionary\\b[^>]*>(.*?)</NSDictionary>"
                                                                       options:NSRegularExpressionDotMatchesLineSeparators error:nil];
    NSMutableArray<NSString *> *blocks = [NSMutableArray array];
    for (NSTextCheckingResult *m in [re matchesInString:body options:0 range:NSMakeRange(0, body.length)]) {
        if (m.numberOfRanges >= 2) [blocks addObject:[body substringWithRange:[m rangeAtIndex:1]]];
    }
    return blocks;
}

static NSString *TMValueAttrForTag(NSString *block, NSString *tag) {
    NSString *pattern = [NSString stringWithFormat:@"<%@\\b[^>]*\\bvalue=\"([^\"]*)\"", tag];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:block options:0 range:NSMakeRange(0, block.length)];
    if (!m || m.numberOfRanges < 2) return nil;
    return [block substringWithRange:[m rangeAtIndex:1]];
}

static NSDictionary<NSString *, NSString *> *TMLayerNameToIDMap(NSString *text) {
    NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *dups = [NSMutableSet set];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"<([A-Za-z_][A-Za-z0-9_]*Layer)\\b([^>]*)>"
                                                                       options:0 error:nil];
    for (NSTextCheckingResult *m in [re matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
        NSString *tag = [text substringWithRange:m.range];
        NSDictionary *attrs = TMXMLAttributes(tag);
        NSString *ident = attrs[@"id"];
        NSString *name = attrs[@"name"];
        if (!ident.length || !name.length) continue;
        NSString *existing = map[name];
        if (existing && ![existing isEqualToString:ident]) [dups addObject:name];
        else if (!existing) map[name] = ident;
    }
    for (NSString *dup in dups) [map removeObjectForKey:dup];
    return map;
}

static NSSet<NSString *> *TMLayerIDsInText(NSString *text) {
    NSMutableSet<NSString *> *ids = [NSMutableSet set];
    for (NSString *ident in TMLayerNameToIDMap(text).allValues) [ids addObject:ident];
    // Layers without a name still need to be tracked when splitting a plane.
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"<([A-Za-z_][A-Za-z0-9_]*Layer)\\b([^>]*)>"
                                                                       options:0 error:nil];
    for (NSTextCheckingResult *m in [re matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
        NSDictionary *attrs = TMXMLAttributes([text substringWithRange:m.range]);
        NSString *ident = attrs[@"id"];
        if (ident.length) [ids addObject:ident];
    }
    return ids;
}

static NSArray<NSDictionary *> *TMStateRecordsFromPropertyBlocks(NSArray<NSString *> *blocks,
                                                                 NSDictionary<NSString *, NSString *> *nameToID) {
    NSMutableArray<NSDictionary *> *records = [NSMutableArray array];
    for (NSString *block in blocks) {
        NSString *name = TMValueAttrForTag(block, @"layerName");
        NSString *keyPath = TMValueAttrForTag(block, @"keyPath");
        if (!name.length || !keyPath.length) continue;
        NSString *ident = nameToID[name];
        if (!ident.length) continue;
        NSMutableDictionary<NSString *, NSNumber *> *values = [NSMutableDictionary dictionary];
        NSArray *pairs = @[ @[ @"v_lock", @"Locked" ], @[ @"v_home", @"Unlock" ], @[ @"v_sleep", @"Sleep" ] ];
        for (NSArray *pair in pairs) {
            NSString *raw = TMValueAttrForTag(block, pair[0]);
            if (!raw.length) continue;
            double v = raw.doubleValue;
            if (!isfinite(v)) continue;
            values[pair[1]] = @(v);
        }
        if (values.count == 0) continue;
        [records addObject:@{ @"id": ident, @"keyPath": keyPath, @"values": values }];
    }
    return records;
}

static NSArray<NSDictionary *> *TMParallaxEntriesFromBlocks(NSArray<NSString *> *blocks,
                                                            NSDictionary<NSString *, NSString *> *nameToID) {
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (NSString *block in blocks) {
        NSString *name = TMValueAttrForTag(block, @"layerName");
        NSString *keyPath = TMValueAttrForTag(block, @"keyPath");
        NSString *maxRaw = TMValueAttrForTag(block, @"mapMaxTo");
        NSString *minRaw = TMValueAttrForTag(block, @"mapMinTo");
        if (!name.length || !keyPath.length || !maxRaw.length || !minRaw.length) continue;
        NSString *ident = nameToID[name];
        if (!ident.length) continue;
        double mid = (maxRaw.doubleValue + minRaw.doubleValue) / 2.0;
        if (!isfinite(mid)) continue;
        [entries addObject:@{ @"id": ident, @"keyPath": keyPath, @"midpoint": @(mid) }];
    }
    return entries;
}

static void TMAppendStateSetter(NSMutableString *out, NSString *ident, NSString *keyPath, double value) {
    [out appendFormat:@"          <LKStateSetValue targetId=\"%@\" keyPath=\"%@\">\n", ident, keyPath];
    [out appendFormat:@"            <value type=\"real\" value=\"%@\"/>\n", TMTrimmedNumber(value)];
    [out appendString:@"          </LKStateSetValue>\n"];
}

static NSString *TMGeneratedStatesXML(NSArray<NSDictionary *> *records,
                                      NSArray<NSDictionary *> *parallax,
                                      NSSet<NSString *> *planeIDs) {
    NSMutableDictionary<NSString *, NSNumber *> *overrides = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in parallax) {
        NSString *key = [NSString stringWithFormat:@"%@\t%@", entry[@"id"], entry[@"keyPath"]];
        overrides[key] = entry[@"midpoint"];
    }
    NSMutableString *out = [NSMutableString stringWithString:@"    <states>\n"];
    for (NSString *state in @[ @"Locked", @"Unlock", @"Sleep" ]) {
        [out appendFormat:@"      <LKState name=\"%@\">\n", state];
        NSMutableString *elems = [NSMutableString string];
        NSMutableSet<NSString *> *emitted = [NSMutableSet set];
        for (NSDictionary *rec in records) {
            NSString *ident = rec[@"id"];
            if (![planeIDs containsObject:ident]) continue;
            NSString *keyPath = rec[@"keyPath"];
            NSString *key = [NSString stringWithFormat:@"%@\t%@", ident, keyPath];
            if ([emitted containsObject:key]) continue;
            NSNumber *value = overrides[key] ?: ((NSDictionary *)rec[@"values"])[state];
            if (!value) continue;
            [emitted addObject:key];
            TMAppendStateSetter(elems, ident, keyPath, value.doubleValue);
        }
        for (NSDictionary *entry in parallax) {
            NSString *ident = entry[@"id"];
            if (![planeIDs containsObject:ident]) continue;
            NSString *keyPath = entry[@"keyPath"];
            NSString *key = [NSString stringWithFormat:@"%@\t%@", ident, keyPath];
            if ([emitted containsObject:key]) continue;
            [emitted addObject:key];
            TMAppendStateSetter(elems, ident, keyPath, [entry[@"midpoint"] doubleValue]);
        }
        if (elems.length) {
            [out appendString:@"        <elements>\n"];
            [out appendString:elems];
            [out appendString:@"        </elements>\n"];
        } else {
            [out appendString:@"        <elements/>\n"];
        }
        [out appendString:@"      </LKState>\n"];
    }
    [out appendString:@"    </states>\n"];
    return out;
}

static void TMRemoveElementBlocks(NSMutableString *text, NSString *tag) {
    NSString *pattern = [NSString stringWithFormat:@"<%@\\b[^>]*>.*?</%@>", tag, tag];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern
                                                                       options:NSRegularExpressionDotMatchesLineSeparators error:nil];
    NSInteger guard = 0;
    while (guard++ < 8) {
        NSTextCheckingResult *m = [re firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
        if (!m) break;
        NSRange ls = [text lineRangeForRange:NSMakeRange(m.range.location, 0)];
        NSRange le = [text lineRangeForRange:NSMakeRange(NSMaxRange(m.range) - 1, 0)];
        NSRange cut = NSMakeRange(ls.location, NSMaxRange(le) - ls.location);
        if (cut.length > text.length) break;
        [text deleteCharactersInRange:cut];
    }
}

static void TMFixCAPlaygroundPCAnimation(NSMutableString *text, BOOL *changed) {
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"<p\\b([^>]*)>(.*?)</p>"
                                                                       options:NSRegularExpressionDotMatchesLineSeparators error:nil];
    NSArray<NSTextCheckingResult *> *matches = [re matchesInString:text options:0 range:NSMakeRange(0, text.length)];
    for (NSInteger i = (NSInteger)matches.count - 1; i >= 0; i--) {
        NSTextCheckingResult *m = matches[(NSUInteger)i];
        NSString *attrs = [text substringWithRange:[m rangeAtIndex:1]];
        NSString *body = [text substringWithRange:[m rangeAtIndex:2]];
        NSString *replacement = [NSString stringWithFormat:@"<animation%@>%@</animation>", attrs, body];
        [text replaceCharactersInRange:m.range withString:replacement];
        if (changed) *changed = YES;
    }
}

static void TMClampSepiaFilters(NSMutableString *text, BOOL *changed) {
    NSRegularExpression *blockRe = [NSRegularExpression regularExpressionWithPattern:@"<CIFilter\\b[^>]*\\bfilter=\"CISepiaTone\"[^>]*>.*?</CIFilter>"
                                                                            options:NSRegularExpressionDotMatchesLineSeparators error:nil];
    NSRegularExpression *valRe = [NSRegularExpression regularExpressionWithPattern:@"(<inputIntensity\\b[^>]*\\bvalue=\")([^\"]*)(\")"
                                                                          options:0 error:nil];
    NSArray<NSTextCheckingResult *> *blocks = [blockRe matchesInString:text options:0 range:NSMakeRange(0, text.length)];
    for (NSInteger i = (NSInteger)blocks.count - 1; i >= 0; i--) {
        NSTextCheckingResult *bm = blocks[(NSUInteger)i];
        NSTextCheckingResult *vm = [valRe firstMatchInString:text options:0 range:bm.range];
        if (!vm || vm.numberOfRanges < 4) continue;
        NSRange rawRange = [vm rangeAtIndex:2];
        double v = [[text substringWithRange:rawRange] doubleValue];
        double clamped = MIN(1.0, MAX(0.0, v));
        if (fabs(clamped - v) < 1e-9) continue;
        [text replaceCharactersInRange:rawRange withString:TMTrimmedNumber(clamped)];
        if (changed) *changed = YES;
    }
}

static BOOL TMFloatingMainIsSynthesized(NSString *path) {
    if (!path.length) return NO;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data || data.length > 8u * 1024u * 1024u) return NO;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text.length) return NO;
    return [text rangeOfString:@"_FLOATING"].location != NSNotFound &&
           [text rangeOfString:@"_CENTER_FLOATING"].location != NSNotFound &&
           [text rangeOfString:@"<CGImage"].location == NSNotFound &&
           [text rangeOfString:@"<style"].location == NSNotFound;
}

static BOOL TMInsertGeneratedStates(NSMutableString *text, NSString *statesXML) {
    NSRange close = [text rangeOfString:@"</CALayer>" options:NSBackwardsSearch];
    if (close.location == NSNotFound) return NO;
    NSString *insertion = [statesXML stringByAppendingString:TMStandardTransitionsXML];
    [text insertString:insertion atIndex:close.location];
    return YES;
}

static BOOL TMBackportParameterizedStyleCAMLPreservingOwnership(NSString *backgroundPath,
                                                                NSString *floatingPath,
                                                                BOOL *changed) {
    NSData *bgData = [NSData dataWithContentsOfFile:backgroundPath];
    if (!bgData || bgData.length > 32u * 1024u * 1024u) return YES;
    NSString *bgText = [[NSString alloc] initWithData:bgData encoding:NSUTF8StringEncoding];
    if (!bgText.length) bgText = [[NSString alloc] initWithData:bgData encoding:NSISOLatin1StringEncoding];
    if (!bgText.length) return YES;

    NSArray<NSString *> *propBlocks = TMNSDictionaryBlocksInSection(bgText, @"wallpaperPropertyGroups");
    NSArray<NSString *> *parallaxBlocks = TMNSDictionaryBlocksInSection(bgText, @"wallpaperParallaxGroups");
    if (propBlocks.count == 0 && parallaxBlocks.count == 0) return YES;

    BOOL didChange = NO;
    NSDictionary<NSString *, NSString *> *nameToID = TMLayerNameToIDMap(bgText);
    NSArray<NSDictionary *> *records = TMStateRecordsFromPropertyBlocks(propBlocks, nameToID);
    NSArray<NSDictionary *> *parallax = TMParallaxEntriesFromBlocks(parallaxBlocks, nameToID);
    if (records.count == 0 && parallax.count == 0) return YES;

    NSMutableString *bgMut = [bgText mutableCopy];
    NSString *floatingNode = nil;
    NSSet<NSString *> *floatingIDs = [NSSet set];

    if (floatingPath.length && TMFloatingMainIsSynthesized(floatingPath)) {
        NSRegularExpression *fRe = [NSRegularExpression regularExpressionWithPattern:@"<CALayer\\b[^>]*\\bid=\"floating\"[^>]*>"
                                                                            options:0 error:nil];
        NSTextCheckingResult *fm = [fRe firstMatchInString:bgText options:0 range:NSMakeRange(0, bgText.length)];
        if (fm) {
            NSRange nr = TMNextCALayerNode(bgText, fm.range.location);
            if (nr.location != NSNotFound) {
                floatingNode = [bgText substringWithRange:nr];
                floatingIDs = TMLayerIDsInText(floatingNode);
                NSRange ls = [bgMut lineRangeForRange:NSMakeRange(nr.location, 0)];
                NSRange le = [bgMut lineRangeForRange:NSMakeRange(NSMaxRange(nr) - 1, 0)];
                NSRange cut = NSMakeRange(ls.location, NSMaxRange(le) - ls.location);
                if (cut.length <= bgMut.length) [bgMut deleteCharactersInRange:cut];
            }
        }
    }

    NSSet<NSString *> *allIDs = TMLayerIDsInText(bgText);
    NSMutableSet<NSString *> *bgIDs = [allIDs mutableCopy];
    if (floatingNode) [bgIDs minusSet:floatingIDs];

    TMRemoveElementBlocks(bgMut, @"style");
    TMRemoveElementBlocks(bgMut, @"states");
    TMRemoveElementBlocks(bgMut, @"stateTransitions");
    // iOS 26 runs CAKeyframeAnimations alongside LKState overrides; iOS 18's
    // snapshot renderer samples the animation and lets it replace a layer's
    // state position (spiderman's Transform Layer 2 jumps to y=600 and drags
    // the foreground Rose layer off its Unlock position). States carry the
    // final geometry here, so drop the parallax keyframes entirely.
    TMRemoveElementBlocks(bgMut, @"animations");
    TMFixCAPlaygroundPCAnimation(bgMut, &didChange);
    TMClampSepiaFilters(bgMut, &didChange);
    NSString *bgStates = TMGeneratedStatesXML(records, parallax, bgIDs);
    if (!TMInsertGeneratedStates(bgMut, bgStates)) return NO;

    NSMutableString *floatingDoc = nil;
    if (floatingNode) {
        NSMutableString *fNode = [floatingNode mutableCopy];
        TMRemoveElementBlocks(fNode, @"animations");
        TMFixCAPlaygroundPCAnimation(fNode, &didChange);
        TMClampSepiaFilters(fNode, &didChange);
        NSString *fStates = TMGeneratedStatesXML(records, parallax, floatingIDs);

        double canvasW = 414.0, canvasH = 896.0, canvasX = 207.0, canvasY = 448.0;
        NSRegularExpression *rootRe = [NSRegularExpression regularExpressionWithPattern:@"<CALayer\\b[^>]*>"
                                                                                options:0 error:nil];
        NSTextCheckingResult *rm = [rootRe firstMatchInString:bgText options:0 range:NSMakeRange(0, bgText.length)];
        if (rm) {
            NSDictionary *attrs = TMXMLAttributes([bgText substringWithRange:rm.range]);
            NSArray<NSString *> *bp = TMNumericComponents(attrs[@"bounds"]);
            NSArray<NSString *> *pp = TMNumericComponents(attrs[@"position"]);
            if (bp.count >= 4) { canvasW = [bp[2] doubleValue]; canvasH = [bp[3] doubleValue]; }
            if (pp.count >= 2) { canvasX = [pp[0] doubleValue]; canvasY = [pp[1] doubleValue]; }
        }
        if (canvasW < 1 || canvasH < 1) { canvasW = 414.0; canvasH = 896.0; canvasX = 207.0; canvasY = 448.0; }

        floatingDoc = [NSMutableString stringWithFormat:
            @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
            @"<caml xmlns=\"http://www.apple.com/CoreAnimation/1.0\">\n"
            @"  <CALayer id=\"__TMFLOATINGROOT__\" name=\"Root Layer\" bounds=\"0 0 %.3f %.3f\" position=\"%.3f %.3f\" zPosition=\"0\" geometryFlipped=\"0\" opacity=\"1\" allowsEdgeAntialiasing=\"1\" allowsGroupOpacity=\"1\" contentsFormat=\"RGBA8\" cornerCurve=\"circular\">\n"
            @"    <sublayers>\n"
            @"%@\n"
            @"    </sublayers>\n"
            @"%@"
            @"%@"
            @"  </CALayer>\n"
            @"</caml>\n",
            canvasW, canvasH, canvasX, canvasY, fNode, fStates, TMStandardTransitionsXML];

        NSString *bgDir = backgroundPath.stringByDeletingLastPathComponent;
        NSString *flDir = floatingPath.stringByDeletingLastPathComponent;
        NSRegularExpression *srcRe = [NSRegularExpression regularExpressionWithPattern:@"<CGImage\\b[^>]*\\bsrc=\"([^\"]+)\""
                                                                               options:0 error:nil];
        NSMutableSet<NSString *> *copied = [NSMutableSet set];
        for (NSTextCheckingResult *m in [srcRe matchesInString:floatingNode options:0 range:NSMakeRange(0, floatingNode.length)]) {
            if (m.numberOfRanges < 2) continue;
            NSString *src = [floatingNode substringWithRange:[m rangeAtIndex:1]];
            if ([copied containsObject:src]) continue;
            [copied addObject:src];
            NSString *srcPath = nil;
            if (!TMResolveCAAssetSource(src, bgDir, &srcPath)) return NO;
            NSString *dstPath = [flDir stringByAppendingPathComponent:src];
            if (!TMPathInside(dstPath, flDir)) return NO;
            if ([[NSFileManager defaultManager] fileExistsAtPath:dstPath]) continue;
            if (!TMCopyAssetPreservingOwnership(srcPath, dstPath, flDir)) return NO;
        }
    }

    if (!TMWriteDataPreservingOwnership([bgMut dataUsingEncoding:NSUTF8StringEncoding], backgroundPath)) return NO;
    if (floatingDoc && !TMWriteDataPreservingOwnership([floatingDoc dataUsingEncoding:NSUTF8StringEncoding], floatingPath)) return NO;
    if (changed) *changed = YES;
    NSLog(@"[tendiesd] backported ParameterizedCA main.caml path=%@ splitFloating=%@",
          backgroundPath.lastPathComponent, floatingDoc ? @"yes" : @"no");
    return YES;
}

static BOOL TMBackportParameterizedPlanesInWallpaperBundle(NSString *bundlePath,
                                                           NSString *label,
                                                           BOOL *changed,
                                                           NSError **error) {
    id plist = TMReadPlist([bundlePath stringByAppendingPathComponent:kMarkerWallpaper]);
    if (![plist isKindOfClass:NSDictionary.class]) return YES;
    NSDictionary *wp = plist;
    id assetsObj = wp[@"assets"];
    if (![assetsObj isKindOfClass:NSDictionary.class]) return YES;
    NSMutableSet<NSString *> *seenBG = [NSMutableSet set];
    for (id groupKey in (NSDictionary *)assetsObj) {
        id groupObj = ((NSDictionary *)assetsObj)[groupKey];
        if (![groupObj isKindOfClass:NSDictionary.class]) continue;
        for (id variantKey in (NSDictionary *)groupObj) {
            id variantObj = ((NSDictionary *)groupObj)[variantKey];
            if (![variantObj isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *variant = variantObj;
            id bgObj = variant[@"backgroundAnimationFileName"];
            if (![bgObj isKindOfClass:NSString.class] || !TMIsSafeComponent((NSString *)bgObj)) continue;
            NSString *bgName = bgObj;
            if ([seenBG containsObject:bgName]) continue;
            [seenBG addObject:bgName];
            id flObj = variant[@"floatingAnimationFileNameKey"] ?: variant[@"floatingAnimationFileName"];
            NSString *flName = ([flObj isKindOfClass:NSString.class] && TMIsSafeComponent((NSString *)flObj)) ? flObj : nil;
            NSString *bgCAML = [[bundlePath stringByAppendingPathComponent:bgName] stringByAppendingPathComponent:@"main.caml"];
            NSString *flCAML = flName.length ? [[bundlePath stringByAppendingPathComponent:flName] stringByAppendingPathComponent:@"main.caml"] : nil;
            BOOL didChange = NO;
            if (!TMBackportParameterizedStyleCAMLPreservingOwnership(bgCAML, flCAML, &didChange)) {
                if (error) *error = TMError(7015, @"Could not backport ParameterizedCA CAML in %@/%@", bundlePath.lastPathComponent, bgName);
                return NO;
            }
            if (didChange) {
                if (changed) *changed = YES;
                NSLog(@"[tendiesd] backported ParameterizedCA planes label=%@ bundle=%@ bg=%@ floating=%@",
                      label ?: @"?", bundlePath.lastPathComponent, bgName, flName ?: @"none");
            }
        }
    }
    return YES;
}

static NSString *TMCGImageSourceInNode(NSString *node) {
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"<CGImage\\b[^>]*\\bsrc=\"([^\"]+)\""
                                                                         options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:node options:0 range:NSMakeRange(0, node.length)];
    if (!m || m.numberOfRanges < 2) return nil;
    return [node substringWithRange:[m rangeAtIndex:1]];
}

static BOOL TMLayerVisibleInLockStates(NSString *camlText, NSString *ident) {
    NSString *needle = [NSString stringWithFormat:@"targetId=\"%@\"", ident];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"<LKStateSetValue\\b[^>]*>.*?</LKStateSetValue>"
                                                                         options:NSRegularExpressionDotMatchesLineSeparators error:nil];
    NSRegularExpression *vre = [NSRegularExpression regularExpressionWithPattern:@"<value\\b[^>]*\\bvalue=\"([^\"]+)\""
                                                                          options:0 error:nil];
    for (NSString *stateName in @[ @"Locked", @"Sleep" ]) {
        NSString *open = [NSString stringWithFormat:@"<LKState name=\"%@\">", stateName];
        NSRange o = [camlText rangeOfString:open];
        if (o.location == NSNotFound) continue;
        NSRange c = [camlText rangeOfString:@"</LKState>" options:0
                                      range:NSMakeRange(NSMaxRange(o), camlText.length - NSMaxRange(o))];
        if (c.location == NSNotFound) continue;
        NSRange sectionRange = NSMakeRange(o.location, NSMaxRange(c) - o.location);
        for (NSTextCheckingResult *m in [re matchesInString:camlText options:0 range:sectionRange]) {
            NSString *block = [camlText substringWithRange:m.range];
            if ([block rangeOfString:needle].location == NSNotFound) continue;
            if ([block rangeOfString:@"keyPath=\"opacity\""].location == NSNotFound) continue;
            NSTextCheckingResult *vm = [vre firstMatchInString:block options:0 range:NSMakeRange(0, block.length)];
            if (vm && vm.numberOfRanges >= 2) {
                double value = [[block substringWithRange:[vm rangeAtIndex:1]] doubleValue];
                if (value < 0.5) return NO;
            }
        }
    }
    return YES;
}

static NSString *TMSectionOpenTagBefore(NSString *text, NSUInteger loc) {
    NSRange stateOpen = [text rangeOfString:@"<LKState " options:NSBackwardsSearch range:NSMakeRange(0, loc)];
    NSRange transOpen = [text rangeOfString:@"<LKStateTransition " options:NSBackwardsSearch range:NSMakeRange(0, loc)];
    NSRange best = NSMakeRange(NSNotFound, 0);
    if (stateOpen.location != NSNotFound) best = stateOpen;
    if (transOpen.location != NSNotFound && (best.location == NSNotFound || transOpen.location > best.location)) best = transOpen;
    if (best.location == NSNotFound) return nil;
    NSRange gt = [text rangeOfString:@">" options:0 range:NSMakeRange(best.location, text.length - best.location)];
    if (gt.location == NSNotFound) return nil;
    return [text substringWithRange:NSMakeRange(best.location, gt.location - best.location + 1)];
}

static BOOL TMInsertElementBlockIntoSection(NSMutableString *xml, NSString *sectionOpenTag, NSString *block) {
    if (!xml || !sectionOpenTag.length || !block.length) return NO;
    NSString *closeTag = [sectionOpenTag hasPrefix:@"<LKState "] ? @"</LKState>" : @"</LKStateTransition>";
    NSRange sec = [xml rangeOfString:sectionOpenTag];
    if (sec.location == NSNotFound) return NO;
    NSRange closeR = [xml rangeOfString:closeTag options:0
                                  range:NSMakeRange(NSMaxRange(sec), xml.length - NSMaxRange(sec))];
    if (closeR.location == NSNotFound) return NO;
    NSRange body = NSMakeRange(NSMaxRange(sec), closeR.location - NSMaxRange(sec));
    NSRange selfClose = [xml rangeOfString:@"<elements/>" options:0 range:body];
    if (selfClose.location != NSNotFound) {
        NSRange ls = [xml lineRangeForRange:NSMakeRange(selfClose.location, 0)];
        NSString *indent = [xml substringWithRange:NSMakeRange(ls.location, selfClose.location - ls.location)];
        if (indent.length > 40 || [indent rangeOfString:@"<"].location != NSNotFound) indent = @"        ";
        NSString *replacement = [NSString stringWithFormat:@"<elements>\n%@%@</elements>", block, indent];
        [xml replaceCharactersInRange:selfClose withString:replacement];
        return YES;
    }
    NSRange openEl = [xml rangeOfString:@"<elements>" options:0 range:body];
    if (openEl.location == NSNotFound) return NO;
    NSRange closeEl = [xml rangeOfString:@"</elements>" options:0
                                  range:NSMakeRange(NSMaxRange(openEl), closeR.location - NSMaxRange(openEl))];
    if (closeEl.location == NSNotFound) return NO;
    NSRange closeLine = [xml lineRangeForRange:NSMakeRange(closeEl.location, 0)];
    NSString *b = [block hasSuffix:@"\n"] ? block : [block stringByAppendingString:@"\n"];
    NSUInteger insertAt = closeLine.location;
    NSString *prefix = @"";
    if (closeLine.location <= openEl.location) {
        insertAt = closeEl.location;
        prefix = @"\n";
    } else if (insertAt > 0 && [xml characterAtIndex:insertAt - 1] != '\n') {
        prefix = @"\n";
    }
    [xml insertString:[prefix stringByAppendingString:b] atIndex:insertAt];
    return YES;
}

// Collections packs built with CAPlayground sometimes put a full-screen opaque
// backdrop layer in the Floating plane, either a solid color (Checkr1n) or an
// opaque full-canvas image (OppoFindX7Ultra). PosterBoard composites Floating
// above the lock-screen clock, hiding it. Relocate those backdrops into the
// Background plane, carry their state setters/transitions across, and copy
// referenced image assets alongside. Transparent Floating artwork stays put.
static BOOL TMMoveOpaqueFloatingLayersToBackground(NSString *floatingPath, NSString *backgroundPath, BOOL *changed) {
    NSData *fData = [NSData dataWithContentsOfFile:floatingPath];
    if (!fData || fData.length > 32u * 1024u * 1024u) return YES;
    NSString *fText = [[NSString alloc] initWithData:fData encoding:NSUTF8StringEncoding];
    if (!fText.length) return YES;

    NSRange rootRange = TMNextCALayerNode(fText, 0);
    if (rootRange.location == NSNotFound) return YES;
    NSString *rootNode = [fText substringWithRange:rootRange];
    NSUInteger rootTagEnd = TMTagEnd(rootNode, 0, rootNode.length);
    if (rootTagEnd == NSNotFound) return YES;
    NSDictionary *rootAttrs = TMXMLAttributes([rootNode substringToIndex:rootTagEnd + 1]);
    NSArray<NSString *> *canvasParts = TMNumericComponents(rootAttrs[@"bounds"]);
    if (canvasParts.count < 4) return YES;
    double canvasW = [canvasParts[2] doubleValue];
    double canvasH = [canvasParts[3] doubleValue];
    if (canvasW <= 0 || canvasH <= 0) return YES;

    NSString *floatingDir = floatingPath.stringByDeletingLastPathComponent;
    NSString *backgroundDir = backgroundPath.stringByDeletingLastPathComponent;
    NSMutableString *fMut = [fText mutableCopy];
    NSMutableString *bMut = nil;
    BOOL movedAny = NO;
    NSInteger guard = 0;
    while (guard++ < 64) {
        NSRange searchRange = NSMakeRange(0, fMut.length);
        NSDictionary *candidate = nil;
        while (searchRange.location < fMut.length) {
            NSRange nr = TMNextCALayerNode(fMut, searchRange.location);
            if (nr.location == NSNotFound) break;
            NSUInteger elemTagEnd = TMTagEnd(fMut, nr.location, NSMaxRange(nr));
            NSUInteger resume = elemTagEnd == NSNotFound ? NSMaxRange(nr) : elemTagEnd + 1;
            searchRange = NSMakeRange(resume, fMut.length - resume);
            NSString *node = [fMut substringWithRange:nr];
            NSUInteger tagEnd = TMTagEnd(node, 0, node.length);
            if (tagEnd == NSNotFound) continue;
            NSString *openTag = [node substringToIndex:tagEnd + 1];
            NSDictionary *attrs = TMXMLAttributes(openTag);
            NSString *ident = attrs[@"id"];
            if (!ident.length) continue;
            if ([ident isEqualToString:@"__capRootLayer__"]) continue;
            if ([node rangeOfString:@"<sublayers"].location != NSNotFound) continue;
            NSArray<NSString *> *bounds = TMNumericComponents(attrs[@"bounds"]);
            NSArray<NSString *> *pos = TMNumericComponents(attrs[@"position"]);
            if (bounds.count < 4 || pos.count < 2) continue;
            double w = [bounds[2] doubleValue], h = [bounds[3] doubleValue];
            double px = [pos[0] doubleValue], py = [pos[1] doubleValue];
            if (w < canvasW * 0.95 || h < canvasH * 0.95) continue;
            if (w > canvasW * 1.25 || h > canvasH * 1.25) continue;
            if (fabs(px - canvasW / 2.0) > MAX(2.0, canvasW * 0.02)) continue;
            if (fabs(py - canvasH / 2.0) > MAX(2.0, canvasH * 0.02)) continue;
            double opacity = attrs[@"opacity"] ? [attrs[@"opacity"] doubleValue] : 1.0;
            if (opacity < 0.5) continue;
            if (!TMLayerVisibleInLockStates(fMut, ident)) continue;

            NSString *assetSrc = nil;
            BOOL opaque = NO;
            if ([node rangeOfString:@"<CGImage"].location != NSNotFound) {
                NSString *src = TMCGImageSourceInNode(node);
                NSString *srcPath = nil;
                if (src.length && TMResolveCAAssetSource(src, floatingDir, &srcPath)) {
                    opaque = TMImageIsFullyOpaque(srcPath);
                    if (opaque) assetSrc = src;
                }
            } else if ([node rangeOfString:@"<contents"].location == NSNotFound) {
                NSArray<NSString *> *bg = TMNumericComponents(attrs[@"backgroundColor"]);
                opaque = bg.count >= 3 && (bg.count < 4 || [bg[3] doubleValue] >= 0.9);
            }
            if (!opaque) continue;
            if (!bMut) {
                NSData *bData = [NSData dataWithContentsOfFile:backgroundPath];
                if (!bData || bData.length > 32u * 1024u * 1024u) return YES;
                NSString *bText = [[NSString alloc] initWithData:bData encoding:NSUTF8StringEncoding];
                if (!bText.length) return YES;
                bMut = [bText mutableCopy];
            }
            if ([bMut rangeOfString:[NSString stringWithFormat:@"id=\"%@\"", ident]].location != NSNotFound) continue;
            candidate = @{ @"id": ident, @"range": [NSValue valueWithRange:nr], @"node": node,
                           @"asset": assetSrc ?: @"" };
            break;
        }
        if (!candidate) break;
        NSString *ident = candidate[@"id"];
        NSString *assetSrc = candidate[@"asset"];
        NSRange nr = [candidate[@"range"] rangeValue];
        NSString *node = candidate[@"node"];

        if (assetSrc.length) {
            NSString *srcPath = nil, *dstPath = nil;
            if (!TMResolveCAAssetSource(assetSrc, floatingDir, &srcPath)) return NO;
            dstPath = [backgroundDir stringByAppendingPathComponent:assetSrc];
            if (!TMPathInside(dstPath, backgroundDir)) return NO;
            if (!TMCopyAssetPreservingOwnership(srcPath, dstPath, backgroundDir)) return NO;
        }

        NSRange statePatternSearch = [bMut rangeOfString:@"</sublayers>"];
        if (statePatternSearch.location == NSNotFound) break;
        NSRange bLineStart = [bMut lineRangeForRange:NSMakeRange(statePatternSearch.location, 0)];
        NSRange closeName = [bMut rangeOfString:@"</sublayers>" options:0 range:NSMakeRange(bLineStart.location, bMut.length - bLineStart.location)];
        if (closeName.location == NSNotFound) break;
        NSString *indent = [bMut substringWithRange:NSMakeRange(bLineStart.location, closeName.location - bLineStart.location)];
        if (indent.length > 40 || [indent rangeOfString:@"<"].location != NSNotFound) indent = @"      ";
        NSString *insertion = [NSString stringWithFormat:@"%@%@\n", indent, node];
        [bMut insertString:insertion atIndex:bLineStart.location];

        // Remove the original node line(s) from Floating.
        NSRange lineStart = [fMut lineRangeForRange:NSMakeRange(nr.location, 0)];
        NSRange lineEnd = [fMut lineRangeForRange:NSMakeRange(NSMaxRange(nr) - 1, 0)];
        NSRange cut = NSMakeRange(lineStart.location, NSMaxRange(lineEnd) - lineStart.location);
        if (cut.length <= fMut.length) [fMut deleteCharactersInRange:cut];

        // Move every state setter and transition keyed to the layer over to
        // the matching Background state/transition instead of dropping it.
        NSString *escaped = [NSRegularExpression escapedPatternForString:ident];
        NSArray<NSString *> *patterns = @[
            [NSString stringWithFormat:@"<LKStateSetValue\\b[^>]*targetId=\"%@\"[^>]*>.*?</LKStateSetValue>", escaped],
            [NSString stringWithFormat:@"<LKStateTransitionElement\\b[^>]*targetId=\"%@\"[^>]*>.*?</LKStateTransitionElement>", escaped]
        ];
        for (NSString *pattern in patterns) {
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern
                                                                                 options:NSRegularExpressionDotMatchesLineSeparators error:nil];
            NSInteger refGuard = 0;
            while (refGuard++ < 64) {
                NSTextCheckingResult *m = [re firstMatchInString:fMut options:0 range:NSMakeRange(0, fMut.length)];
                if (!m) break;
                NSRange r = m.range;
                NSRange ls = [fMut lineRangeForRange:NSMakeRange(r.location, 0)];
                NSRange le = [fMut lineRangeForRange:NSMakeRange(NSMaxRange(r) - 1, 0)];
                NSRange rc = NSMakeRange(ls.location, NSMaxRange(le) - ls.location);
                if (rc.length > fMut.length) break;
                NSString *block = [fMut substringWithRange:rc];
                NSString *sectionTag = TMSectionOpenTagBefore(fMut, r.location);
                if (sectionTag.length) {
                    (void)TMInsertElementBlockIntoSection(bMut, sectionTag, block);
                }
                [fMut deleteCharactersInRange:rc];
            }
        }
        movedAny = YES;
    }
    if (!movedAny) return YES;
    if (!TMWriteDataPreservingOwnership([fMut dataUsingEncoding:NSUTF8StringEncoding], floatingPath)) return NO;
    if (!TMWriteDataPreservingOwnership([bMut dataUsingEncoding:NSUTF8StringEncoding], backgroundPath)) return NO;
    if (changed) *changed = YES;
    return YES;
}

/// Applies the Floating-plane occluder relocation to every LayeredAnimation
/// variant in one .wallpaper bundle. Used for both Collections descriptors and
/// the per-poster configuration copies PosterBoard actually renders.
static BOOL TMMoveOpaqueFloatingLayersInWallpaperBundle(NSString *bundlePath,
                                                         NSString *label,
                                                         BOOL *changed,
                                                         NSError **error) {
    id plist = TMReadPlist([bundlePath stringByAppendingPathComponent:kMarkerWallpaper]);
    if (![plist isKindOfClass:NSDictionary.class]) return YES;
    NSDictionary *wp = plist;
    id assetsObj = wp[@"assets"];
    if (![assetsObj isKindOfClass:NSDictionary.class]) return YES;
    NSDictionary *assets = assetsObj;
    for (id groupKey in assets) {
        id groupObj = assets[groupKey];
        if (![groupObj isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *group = groupObj;
        for (id variantKey in group) {
            id variantObj = group[variantKey];
            if (![variantObj isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *variant = variantObj;
            if (![variant[@"type"] isEqual:@"LayeredAnimation"]) continue;
            id flObj = variant[@"floatingAnimationFileNameKey"] ?: variant[@"floatingAnimationFileName"];
            id bgObj = variant[@"backgroundAnimationFileName"];
            if (![flObj isKindOfClass:NSString.class] || ![bgObj isKindOfClass:NSString.class]) continue;
            NSString *fl = flObj, *bg = bgObj;
            if (!TMIsSafeComponent(fl) || !TMIsSafeComponent(bg)) continue;
            NSString *floatingDir = [bundlePath stringByAppendingPathComponent:fl];
            NSString *backgroundDir = [bundlePath stringByAppendingPathComponent:bg];
            if (!TMIsDirectory(floatingDir) || !TMIsDirectory(backgroundDir)) continue;
            NSString *floatingCAML = [floatingDir stringByAppendingPathComponent:@"main.caml"];
            NSString *backgroundCAML = [backgroundDir stringByAppendingPathComponent:@"main.caml"];
            BOOL occluderChanged = NO;
            if (!TMMoveOpaqueFloatingLayersToBackground(floatingCAML, backgroundCAML, &occluderChanged)) {
                if (error) *error = TMError(7014, @"Could not relocate Floating backdrop layer in %@", fl);
                return NO;
            }
            if (occluderChanged) {
                if (changed) *changed = YES;
                NSLog(@"[tendiesd] relocated Floating backdrop label=%@ plane=%@", label ?: @"?", fl);
            }
        }
    }
    return YES;
}

static BOOL TMWriteDataWithOwner(NSData *data, NSString *path, uid_t uid, gid_t gid, mode_t mode) {
    if (!data || !path.length) return NO;
    if (![data writeToFile:path options:NSDataWritingAtomic error:nil]) return NO;
    chown(path.fileSystemRepresentation, uid, gid);
    chmod(path.fileSystemRepresentation, mode);
    return YES;
}

static BOOL TMVariantHasValidFloatingPlane(NSString *bundlePath, NSDictionary *variant) {
    for (NSString *key in @[ @"floatingAnimationFileNameKey", @"floatingAnimationFileName" ]) {
        id value = variant[key];
        if (![value isKindOfClass:NSString.class]) continue;
        NSString *name = value;
        if (!TMIsSafeComponent(name)) continue;
        NSString *dir = [bundlePath stringByAppendingPathComponent:name];
        if (TMIsDirectory(dir) &&
            [[NSFileManager defaultManager] fileExistsAtPath:[dir stringByAppendingPathComponent:@"main.caml"]] &&
            [[NSFileManager defaultManager] fileExistsAtPath:[dir stringByAppendingPathComponent:@"index.xml"]]) {
            return YES;
        }
    }
    return NO;
}

static NSString *TMBackgroundCANameForVariant(NSString *bundlePath, NSDictionary *variant) {
    id bg = variant[@"backgroundAnimationFileName"];
    if ([bg isKindOfClass:NSString.class] && TMIsSafeComponent(bg) &&
        TMIsDirectory([bundlePath stringByAppendingPathComponent:bg])) {
        return bg;
    }
    NSArray<NSString *> *children = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:bundlePath error:nil] ?: @[];
    for (NSString *child in [children sortedArrayUsingSelector:@selector(compare:)]) {
        if (![child hasSuffix:@".ca"] || !TMIsDirectory([bundlePath stringByAppendingPathComponent:child])) continue;
        NSString *lower = child.lowercaseString;
        if ([lower rangeOfString:@"floating"].location != NSNotFound ||
            [lower rangeOfString:@"foreground"].location != NSNotFound) continue;
        return child;
    }
    return nil;
}

static NSArray<NSString *> *TMNumericSubdirectories(NSString *dir) {
    NSArray<NSString *> *raw = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *name in raw) {
        if (!TMPathHasIntegerContent(name)) continue;
        if (TMIsDirectory([dir stringByAppendingPathComponent:name])) [out addObject:name];
    }
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

static NSArray<NSString *> *TMWallpaperBundlesInContents(NSString *contentsDir) {
    NSArray<NSString *> *raw = [NSFileManager.defaultManager contentsOfDirectoryAtPath:contentsDir error:nil];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *name in raw) {
        if ([name hasPrefix:@"."] || ![name hasSuffix:@".wallpaper"]) continue;
        NSString *path = [contentsDir stringByAppendingPathComponent:name];
        if (TMIsDirectory(path)) [out addObject:path];
    }
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

static BOOL TMIsValidGalleryOptionsData(NSData *data) {
    if (data.length == 0 || data.length > 256 * 1024) return NO;
    id obj = [NSPropertyListSerialization propertyListWithData:data
                                                       options:NSPropertyListImmutable
                                                        format:NULL
                                                         error:nil];
    if (![obj isKindOfClass:NSDictionary.class]) return NO;
    NSDictionary *dict = obj;
    return [dict[@"$archiver"] isEqual:@"NSKeyedArchiver"] &&
           [dict[@"$objects"] isKindOfClass:NSArray.class] &&
           [dict[@"$top"] isKindOfClass:NSDictionary.class];
}

/// Returns the ATXPosterDescriptorGalleryOptions dictionary inside a decoded
/// NSKeyedArchiver galleryOptions plist, or nil when the shape is not that.
static NSDictionary *TMGalleryOptionsDictionaryFromArchive(id archive) {
    if (![archive isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *dict = archive;
    if (![dict[@"$archiver"] isEqual:@"NSKeyedArchiver"]) return nil;
    NSArray *objects = [dict[@"$objects"] isKindOfClass:NSArray.class] ? dict[@"$objects"] : nil;
    NSDictionary *top = [dict[@"$top"] isKindOfClass:NSDictionary.class] ? dict[@"$top"] : nil;
    id root = top[@"root"];
    if (!root) {
        id first = objects.count > 1 ? objects[1] : nil;
        if (![first isKindOfClass:NSDictionary.class]) return nil;
        return first;
    }
    if (![root isKindOfClass:NSDictionary.class] || ![root[@"CF$UID"] isKindOfClass:NSNumber.class]) return nil;
    NSUInteger uid = [root[@"CF$UID"] unsignedIntegerValue];
    if (uid >= objects.count) return nil;
    id opts = objects[uid];
    if (![opts isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *optsDict = opts;
    return [optsDict[@"$class"] isKindOfClass:NSDictionary.class] ? optsDict : nil;
}

/// A usable galleryOptions archive carries a real display name object, not
/// ATX's `$null` placeholder. The 1.4.11 scanner could pick EmojiPoster's
/// 760-byte archive whose display key is UID 0; Collections rejected it.
static BOOL TMIsCompleteGalleryOptionsData(NSData *data) {
    if (!data.length || data.length > 256 * 1024) return NO;
    id archive = [NSPropertyListSerialization propertyListWithData:data
                                                            options:NSPropertyListImmutable
                                                             format:NULL
                                                              error:nil];
    NSDictionary *opts = TMGalleryOptionsDictionaryFromArchive(archive);
    if (!opts) return NO;
    NSArray *objects = archive[@"$objects"];
    id displayKey = opts[@"displayNameLocalizationKey"];
    if (![displayKey isKindOfClass:NSDictionary.class] || ![displayKey[@"CF$UID"] isKindOfClass:NSNumber.class]) return NO;
    NSUInteger uid = [displayKey[@"CF$UID"] unsignedIntegerValue];
    if (uid == 0 || uid >= objects.count) return NO;
    id name = objects[uid];
    return [name isKindOfClass:NSString.class] && [(NSString *)name length] > 0;
}

/// Clones a stock galleryOptions archive and points its display-name key at
/// the managed pack's display name. Stock Collections archives carry the stock
/// wallpaper name at that UID; leaving it would label the installed wallpaper
/// with a stock title.
static NSData *TMGalleryOptionsDataWithDisplayName(NSData *template, NSString *displayName) {
    if (!template.length) return nil;
    id archiveObj = [NSPropertyListSerialization propertyListWithData:template
                                                               options:NSPropertyListImmutable
                                                                format:NULL
                                                                 error:nil];
    if (![archiveObj isKindOfClass:NSDictionary.class]) return nil;
    NSString *name = displayName.length ? displayName : @"Wallpaper";
    NSDictionary *archive = archiveObj;
    NSMutableArray *objects = [archive[@"$objects"] isKindOfClass:NSArray.class]
        ? [archive[@"$objects"] mutableCopy] : nil;
    if (!objects || objects.count < 2) return nil;
    id optsObj = objects[1];
    if (![optsObj isKindOfClass:NSDictionary.class]) return nil;
    NSMutableDictionary *opts = [optsObj mutableCopy];
    id displayKey = opts[@"displayNameLocalizationKey"];
    if (![displayKey isKindOfClass:NSDictionary.class] || ![displayKey[@"CF$UID"] isKindOfClass:NSNumber.class]) {
        if (objects.count < 4) return nil;
        opts[@"displayNameLocalizationKey"] = @{ @"CF$UID": @2 };
        objects[2] = name;
    } else {
        NSUInteger uid = [displayKey[@"CF$UID"] unsignedIntegerValue];
        if (uid == 0) {
            if (objects.count < 4) return nil;
            opts[@"displayNameLocalizationKey"] = @{ @"CF$UID": @2 };
            objects[2] = name;
        } else if (uid < objects.count) {
            objects[uid] = name;
        } else {
            return nil;
        }
    }
    objects[1] = opts;
    NSMutableDictionary *out = [archive mutableCopy];
    out[@"$objects"] = objects;
    return [NSPropertyListSerialization dataWithPropertyList:out
                                                      format:NSPropertyListXMLFormat_v1_0
                                                     options:0
                                                       error:nil];
}

/// Embedded fallback when no stock Collections descriptor on the device
/// carries a complete galleryOptions archive. Serialized as XML
/// NSKeyedArchiver with the managed wallpaper's display name and null
/// descriptive/spoken keys.
static NSData *TMDefaultGalleryOptionsData(NSString *displayName) {
    NSDictionary *options = @{
        @"$class": @{ @"CF$UID": @3 },
        @"allowsSystemSuggestedComplications": @NO,
        @"allowsSystemSuggestedComplicationsInLandscape": @YES,
        @"descriptiveTextLocalizationKey": @{ @"CF$UID": @0 },
        @"displayNameLocalizationKey": @{ @"CF$UID": @2 },
        @"featuredConfidenceLevel": @1,
        @"focus": @0,
        @"hero": @NO,
        @"inlineComplication": @{ @"CF$UID": @0 },
        @"modularComplications": @{ @"CF$UID": @0 },
        @"modularLandscapeComplications": @{ @"CF$UID": @0 },
        @"onlyEligibleForMadeForFocusSection": @NO,
        @"photoSubtype": @0,
        @"shouldShowAsShuffleStack": @NO,
        @"spokenNameLocalizationKey": @{ @"CF$UID": @0 }
    };
    NSDictionary *klass = @{
        @"$classes": @[ @"ATXPosterDescriptorGalleryOptions", @"NSObject" ],
        @"$classname": @"ATXPosterDescriptorGalleryOptions"
    };
    NSDictionary *archive = @{
        @"$archiver": @"NSKeyedArchiver",
        @"$objects": @[ @"$null", options, displayName.length ? displayName : @"Wallpaper", klass ],
        @"$top": @{ @"root": @{ @"CF$UID": @1 } },
        @"$version": @100000
    };
    return [NSPropertyListSerialization dataWithPropertyList:archive
                                                      format:NSPropertyListXMLFormat_v1_0
                                                     options:0
                                                       error:nil];
}

@implementation TMStore

+ (instancetype)sharedStore {
    static TMStore *store = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ store = [[self alloc] init]; });
    return store;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [self prepareDataDirectory];
    }
    return self;
}

- (NSString *)manifestPath {
    return [kDataDir stringByAppendingPathComponent:@"installed.json"];
}

- (NSString *)tmpDirectory {
    return [kDataDir stringByAppendingPathComponent:@"tmp"];
}

- (void)prepareDataDirectory {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:kDataDir withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:self.tmpDirectory withIntermediateDirectories:YES attributes:nil error:nil];
    uid_t uid; gid_t gid;
    TMGetOwner(@"/var/mobile", &uid, &gid);
    chown(kDataDir.fileSystemRepresentation, uid, gid);
    chmod(kDataDir.fileSystemRepresentation, 0755);
    chmod(self.tmpDirectory.fileSystemRepresentation, 0700);
}

#pragma mark - PosterBoard lookup

- (NSString *)posterBoardContainer:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *listErr = nil;
    NSArray<NSString *> *containers = [fm contentsOfDirectoryAtPath:kContainersDir error:&listErr];
    if (containers.count == 0) {
        NSLog(@"[tendiesd] container scan at %@ failed: count=%lu err=%@ uid=%d",
              kContainersDir, (unsigned long)containers.count, listErr, getuid());
        if (listErr) {
            if (error) *error = TMError(2001, @"Could not list app containers at %@: %@ (uid %d).", kContainersDir, listErr.localizedDescription, getuid());
        } else {
            if (error) *error = TMError(2001, @"No app containers found at %@ (uid %d).", kContainersDir, getuid());
        }
        return nil;
    }

    // Pass 1: match PosterBoard's container metadata identifier.
    for (NSString *name in containers) {
        NSString *container = [kContainersDir stringByAppendingPathComponent:name];
        NSString *metaPath = [container stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"];
        NSDictionary *meta = TMReadPlist(metaPath);
        if (![meta isKindOfClass:NSDictionary.class]) continue;
        if ([meta[@"MCMMetadataIdentifier"] isEqualToString:kPBIdentifier]) {
            return container;
        }
    }

    // Pass 2: metadata unreadable (privacy restrictions, odd container layout).
    // PosterBoard is the sole owner of PRBPosterExtensionDataStore.
    NSString *storeRel = @"Library/Application Support/PRBPosterExtensionDataStore";
    for (NSString *name in containers) {
        NSString *container = [kContainersDir stringByAppendingPathComponent:name];
        if (TMIsDirectory([container stringByAppendingPathComponent:storeRel])) {
            NSLog(@"[tendiesd] PosterBoard container matched by datastore fallback: %@", name);
            return container;
        }
    }

    NSLog(@"[tendiesd] scanned %lu containers, no PosterBoard match", (unsigned long)containers.count);
    if (error) *error = TMError(2002, @"PosterBoard's data container could not be found.");
    return nil;
}

- (NSString *)extensionsRootForContainer:(NSString *)container {
    return [container stringByAppendingPathComponent:kExtensionsRel];
}

#pragma mark - Manifest

- (NSMutableArray<NSMutableDictionary *> *)loadManifest {
    NSData *data = [NSData dataWithContentsOfFile:self.manifestPath];
    if (!data) return [NSMutableArray array];
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![root isKindOfClass:NSDictionary.class]) return [NSMutableArray array];
    id items = root[@"items"];
    if (![items isKindOfClass:NSArray.class]) return [NSMutableArray array];
    NSMutableArray *result = [NSMutableArray array];
    for (id obj in (NSArray *)items) {
        if ([obj isKindOfClass:NSDictionary.class]) [result addObject:[obj mutableCopy]];
    }
    return result;
}

- (NSInteger)manifestSchemaVersion {
    NSData *data = [NSData dataWithContentsOfFile:self.manifestPath];
    if (!data) return kCurrentManifestSchema;
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![root isKindOfClass:NSDictionary.class]) return 1;
    id version = ((NSDictionary *)root)[@"version"];
    if (![version isKindOfClass:NSNumber.class]) return 1;
    return [(NSNumber *)version integerValue];
}

- (BOOL)saveManifest:(NSArray *)items {
    return [self saveManifest:items version:kCurrentManifestSchema];
}

- (BOOL)saveManifest:(NSArray *)items version:(NSInteger)version {
    NSDictionary *root = @{ @"version": @(version), @"items": items };
    NSData *data = [NSJSONSerialization dataWithJSONObject:root
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:nil];
    if (!data) return NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:kDataDir withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL ok = [data writeToFile:self.manifestPath options:NSDataWritingAtomic error:nil];
    if (ok) {
        uid_t uid; gid_t gid;
        TMGetOwner(@"/var/mobile", &uid, &gid);
        chown(self.manifestPath.fileSystemRepresentation, uid, gid);
        chmod(self.manifestPath.fileSystemRepresentation, 0644);
    }
    return ok;
}

#pragma mark - Device screen class

- (NSString *)identityCachePath {
    return [kDataDir stringByAppendingPathComponent:kScreenClassCacheName];
}

- (NSDictionary<NSString *, NSString *> *)readIdentityCache {
    NSData *data = [NSData dataWithContentsOfFile:self.identityCachePath];
    if (!data) return @{};
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![root isKindOfClass:NSDictionary.class]) return @{};
    NSString *screenClass = ((NSDictionary *)root)[@"screenClass"];
    NSString *deviceModel = ((NSDictionary *)root)[@"deviceModel"];
    return @{
        @"screenClass": TMIsValidScreenClass(screenClass) ? screenClass : @"",
        @"deviceModel": TMIsValidDeviceModel(deviceModel) ? deviceModel : @""
    };
}

- (NSString *)unameDeviceModel {
    struct utsname uts;
    if (uname(&uts) == 0) {
        NSString *machine = [NSString stringWithUTF8String:uts.machine];
        if (TMIsValidDeviceModel(machine)) return machine;
    }
    return nil;
}

- (void)updateIdentityCacheWithRequest:(NSDictionary *)request {
    NSDictionary<NSString *, NSString *> *cache = [self readIdentityCache];
    NSString *model = TMTrimmedRequestString(request, @"deviceModel");
    if (!TMIsValidDeviceModel(model)) model = cache[@"deviceModel"];
    if (!TMIsValidDeviceModel(model)) model = [self unameDeviceModel];
    NSString *screenClass = TMTrimmedRequestString(request, @"screenClass");
    if (!TMIsValidScreenClass(screenClass)) screenClass = cache[@"screenClass"];
    if (!TMIsValidScreenClass(screenClass) && model.length) screenClass = TMModelScreenClassMap()[model];
    if (!TMIsValidDeviceModel(model)) model = nil;
    if (!TMIsValidScreenClass(screenClass)) screenClass = nil;
    if (!model && !screenClass) return;
    if (([cache[@"deviceModel"] isEqual:model ?: @""] && [cache[@"screenClass"] isEqual:screenClass ?: @""])) return;

    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    if (model) out[@"deviceModel"] = model;
    if (screenClass) out[@"screenClass"] = screenClass;
    NSData *data = [NSJSONSerialization dataWithJSONObject:out options:NSJSONWritingPrettyPrinted error:nil];
    if (!data) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:kDataDir withIntermediateDirectories:YES attributes:nil error:nil];
    if ([data writeToFile:self.identityCachePath options:NSDataWritingAtomic error:nil]) {
        uid_t uid; gid_t gid;
        TMGetOwner(@"/var/mobile", &uid, &gid);
        chown(self.identityCachePath.fileSystemRepresentation, uid, gid);
        chmod(self.identityCachePath.fileSystemRepresentation, 0644);
    }
}

- (NSString *)resolvedDeviceModelForRequest:(NSDictionary *)request updateCache:(BOOL)updateCache {
    if (updateCache) [self updateIdentityCacheWithRequest:request];
    NSDictionary<NSString *, NSString *> *cache = [self readIdentityCache];
    NSString *model = TMTrimmedRequestString(request, @"deviceModel");
    if (!TMIsValidDeviceModel(model)) model = cache[@"deviceModel"];
    if (!TMIsValidDeviceModel(model)) model = [self unameDeviceModel];
    return TMIsValidDeviceModel(model) ? model : nil;
}

- (NSString *)resolvedScreenClassForRequest:(NSDictionary *)request updateCache:(BOOL)updateCache {
    if (updateCache) [self updateIdentityCacheWithRequest:request];
    NSDictionary<NSString *, NSString *> *cache = [self readIdentityCache];
    NSString *screenClass = TMTrimmedRequestString(request, @"screenClass");
    if (!TMIsValidScreenClass(screenClass)) screenClass = cache[@"screenClass"];
    if (!TMIsValidScreenClass(screenClass)) {
        NSString *model = [self resolvedDeviceModelForRequest:request updateCache:NO];
        if (model.length) screenClass = TMModelScreenClassMap()[model];
    }
    return TMIsValidScreenClass(screenClass) ? screenClass : nil;
}

/// Rewrites one descriptor folder from whichever logical screen class it was
/// authored for to the device's class: directory/asset names, plist string
/// references, Wallpaper.plist logicalScreenClass, and productTypes.
- (BOOL)adaptScreenClassInFolder:(NSString *)folder
                     targetClass:(NSString *)targetClass
                     deviceModel:(NSString *)deviceModel
                      oldClasses:(NSArray<NSString *> *)knownOldClasses
                         changed:(BOOL *)changed
                           error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *oldClasses = [NSMutableArray array];
    for (NSString *c in knownOldClasses) {
        if (TMIsValidScreenClass(c) && ![c isEqualToString:targetClass] && ![oldClasses containsObject:c]) {
            [oldClasses addObject:c];
        }
    }

    NSArray<NSString *> *relPaths = [[fm subpathsAtPath:folder] sortedArrayUsingSelector:@selector(compare:)];
    if (!relPaths) relPaths = @[];
    NSUInteger scanned = 0;
    for (NSString *rel in relPaths) {
        if (++scanned > 20000) break;
        for (NSString *token in TMScreenClassesInString(rel)) {
            if (![token isEqualToString:targetClass] && ![oldClasses containsObject:token]) {
                [oldClasses addObject:token];
            }
        }
        NSString *full = [folder stringByAppendingPathComponent:rel];
        if (!TMPlistCandidate(full) || TMIsDirectory(full)) continue;
        NSPropertyListFormat format = 0;
        id plist = TMReadPlistWithFormat(full, &format);
        if (plist) TMAddScreenClassesFromObject(plist, oldClasses);
    }
    [oldClasses removeObject:targetClass];

    BOOL didChange = NO;

    // Deepest paths first so children move before their parent directories are renamed.
    NSArray<NSString *> *deepestFirst = [relPaths sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSUInteger ca = a.pathComponents.count;
        NSUInteger cb = b.pathComponents.count;
        if (ca != cb) return ca > cb ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];
    }];

    for (NSString *rel in deepestFirst) {
        NSString *name = rel.lastPathComponent;
        NSString *newName = TMObjectReplacingScreenClasses(name, oldClasses, targetClass);
        if ([newName isEqualToString:name]) continue;
        if (!TMIsSafeComponent(newName)) {
            if (error) *error = TMError(5001, @"Refusing unsafe rewritten name %@", newName);
            return NO;
        }
        NSString *src = [folder stringByAppendingPathComponent:rel];
        NSString *parentRel = rel.stringByDeletingLastPathComponent;
        NSString *dst = parentRel.length
            ? [[folder stringByAppendingPathComponent:parentRel] stringByAppendingPathComponent:newName]
            : [folder stringByAppendingPathComponent:newName];
        if (!TMPathInside(dst, folder)) {
            if (error) *error = TMError(5002, @"Rewritten path escaped descriptor folder.");
            return NO;
        }
        if ([fm fileExistsAtPath:dst]) {
            if (error) *error = TMError(5003, @"Cannot rename %@ to %@: destination exists.", name, newName);
            return NO;
        }
        NSError *moveErr = nil;
        if (![fm moveItemAtPath:src toPath:dst error:&moveErr]) {
            if (error) *error = moveErr ?: TMError(5004, @"Could not rename %@", name);
            return NO;
        }
        didChange = YES;
    }

    if (oldClasses.count > 0 || targetClass.length > 0) {
        // Every rename above replaces the same screen-class tokens in a path
        // component, so the post-rename path list derives from relPaths without
        // a second full directory walk.
        NSMutableArray<NSString *> *afterPaths = [NSMutableArray arrayWithCapacity:relPaths.count];
        for (NSString *rel in relPaths) {
            [afterPaths addObject:TMObjectReplacingScreenClasses(rel, oldClasses, targetClass)];
        }
        for (NSString *rel in afterPaths) {
            NSString *full = [folder stringByAppendingPathComponent:rel];
            if (TMIsDirectory(full) || !TMPlistCandidate(full)) continue;
            NSPropertyListFormat format = 0;
            id original = TMReadPlistWithFormat(full, &format);
            if (!original) continue;
            id updated = TMObjectReplacingScreenClasses(original, oldClasses, targetClass);
            BOOL isWallpaperPlist = [full.lastPathComponent isEqualToString:kMarkerWallpaper];
            if (isWallpaperPlist && [updated isKindOfClass:NSDictionary.class]) {
                NSMutableDictionary *dict = [updated mutableCopy];
                dict[@"logicalScreenClass"] = targetClass;
                if (TMIsValidDeviceModel(deviceModel)) dict[@"productTypes"] = @[ deviceModel ];
                updated = dict;
            }
            if ([updated isEqual:original]) continue;
            if (!TMWritePlistPreservingOwnership(updated, full, format)) {
                if (error) *error = TMError(5005, @"Could not write %@", full.lastPathComponent);
                return NO;
            }
            didChange = YES;
        }
    }

    if (changed) *changed = didChange;
    return YES;
}

#pragma mark - Descriptor discovery (mirrors AirCard's TendiesEngine rules)

- (BOOL)isDescriptorFolder:(NSString *)path {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (!TMIsDirectory(path)) return NO;
    NSString *name = path.lastPathComponent;
    if ([name hasPrefix:@"."] || [name isEqualToString:@"__MACOSX"]) return NO;

    static NSSet<NSString *> *ignored = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ignored = [NSSet setWithArray:@[
            @"container", @"library", @"application support", @"prbposterextensiondatastore",
            @"extensions", @"descriptors", @"ordered-descriptors",
            @"mercury-descriptors", @"mercurydescriptors",
            @"video-descriptors", @"videodescriptors"
        ]];
    });
    if ([ignored containsObject:name.lowercaseString]) return NO;

    if ([fm fileExistsAtPath:[path stringByAppendingPathComponent:@"versions"]]) return YES;
    if ([fm fileExistsAtPath:[path stringByAppendingPathComponent:@"providerInfo.plist"]]) return YES;
    if ([fm fileExistsAtPath:[path stringByAppendingPathComponent:kMarkerDescriptorID]]) return YES;
    if ([fm fileExistsAtPath:[path stringByAppendingPathComponent:kMarkerWallpaper]]) return YES;
    if ([path.pathExtension.lowercaseString isEqualToString:@"wallpaper"]) return YES;
    return NO;
}

- (NSString *)normalizeExtension:(NSString *)ext {
    if ([ext isEqualToString:kExtCollectionsModern]) return kExtCollections;
    if ([ext isEqualToString:kExtMercuryModern]) return kExtMercury;
    return ext;
}

- (NSString *)determineExtensionForFolder:(NSString *)folder root:(NSString *)root {
    NSArray<NSString *> *components = folder.pathComponents;
    for (NSUInteger i = 0; i < components.count; i++) {
        NSString *lower = components[i].lowercaseString;
        if ([lower isEqualToString:@"extensions"] && i + 1 < components.count) {
            NSString *candidate = components[i + 1];
            if ([candidate containsString:@"."]) return [self normalizeExtension:candidate];
        }
        if ([lower isEqualToString:@"descriptors"] && i > 0) {
            NSString *candidate = components[i - 1];
            if ([candidate containsString:@"."] && [candidate rangeOfString:@"store"].location == NSNotFound) {
                return [self normalizeExtension:candidate];
            }
        }
    }

    id meta = TMReadPlist([folder stringByAppendingPathComponent:kMarkerSuggestion]);
    if ([meta isKindOfClass:NSDictionary.class]) {
        id objects = meta[@"$objects"];
        if ([objects isKindOfClass:NSArray.class]) {
            for (id obj in (NSArray *)objects) {
                if ([obj isKindOfClass:NSString.class]) {
                    NSString *s = obj;
                    if ([s hasPrefix:@"com.apple."] && [s rangeOfString:@"Poster"].location != NSNotFound) {
                        return [self normalizeExtension:s];
                    }
                }
            }
        }
    }

    NSString *descID = [NSString stringWithContentsOfFile:[folder stringByAppendingPathComponent:kMarkerDescriptorID]
                                                 encoding:NSUTF8StringEncoding error:nil];
    if (descID) {
        NSString *trimmed = [descID stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([trimmed hasPrefix:@"v4"] || [trimmed hasPrefix:@"v5"] || [trimmed hasPrefix:@"v6"] ||
            [trimmed rangeOfString:@".color"].location != NSNotFound) {
            return kExtMercury;
        }
    }

    NSString *lowerPath = folder.lowercaseString;
    if ([root isKindOfClass:NSString.class] && [lowerPath hasPrefix:root.lowercaseString]) {
        lowerPath = [lowerPath substringFromIndex:root.length];
    }
    // Only the top-level container folder names the provider, matching Nugget:
    // video-descriptor is a Photos live wallpaper; descriptor/VideoCAML is a
    // Collections looping wallpaper whose inner folder happens to say Video.
    NSString *top = @"";
    for (NSString *component in [lowerPath pathComponents]) {
        if (component.length && ![component isEqualToString:@"/"]) {
            top = component;
            break;
        }
    }
    if ([top rangeOfString:@"mercury"].location != NSNotFound) return kExtMercury;
    if ([top rangeOfString:@"video-descriptor"].location != NSNotFound ||
        [top rangeOfString:@"photos"].location != NSNotFound) return kExtPhotos;
    if ([top rangeOfString:@"collection"].location != NSNotFound ||
        [top rangeOfString:@"wallpaperkit"].location != NSNotFound) return kExtCollections;
    if ([top rangeOfString:@"kaleidoscope"].location != NSNotFound) {
        return @"com.apple.Posters.KaleidoscopePosterApp.KaleidoscopePoster";
    }
    if ([top rangeOfString:@"unity"].location != NSNotFound) {
        return @"com.apple.Posters.UnityPosterApp.UnityPosterExtension";
    }
    return kExtCollections;
}

- (NSArray<NSDictionary *> *)findDescriptorsInRoot:(NSString *)root error:(NSError **)error {
    if ([self isDescriptorFolder:root]) {
        return @[ @{ @"url": root, @"ext": [self determineExtensionForFolder:root root:root] } ];
    }
    NSMutableArray<NSDictionary *> *results = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDirectoryEnumerator<NSString *> *enumerator =
        [fm enumeratorAtPath:root];
    for (NSString *rel in enumerator) {
        NSString *full = [root stringByAppendingPathComponent:rel];
        NSString *name = full.lastPathComponent;
        if ([name isEqualToString:@"__MACOSX"]) {
            [enumerator skipDescendants];
            continue;
        }
        if (!TMIsDirectory(full)) continue;
        if ([self isDescriptorFolder:full]) {
            [results addObject:@{ @"url": full, @"ext": [self determineExtensionForFolder:full root:root] }];
            [enumerator skipDescendants];
        }
    }
    if (results.count == 0) {
        if (error) *error = TMError(3001, @"No wallpaper descriptors found in the archive.");
        return nil;
    }
    return results;
}

#pragma mark - Plist ID rewriting

static NSString *TMNumericToken(id value) {
    NSString *s = nil;
    if ([value isKindOfClass:NSNumber.class]) {
        s = [(NSNumber *)value stringValue];
    } else if ([value isKindOfClass:NSString.class]) {
        s = [(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    }
    if (s.length == 0 || !TMPathHasIntegerContent(s)) return nil;
    return s;
}

static BOOL TMWriteDataPreservingOwnership(NSData *data, NSString *path) {
    struct stat st;
    BOOL existed = stat(path.fileSystemRepresentation, &st) == 0;
    if (!data || ![data writeToFile:path options:NSDataWritingAtomic error:nil]) return NO;
    if (existed) {
        chown(path.fileSystemRepresentation, st.st_uid, st.st_gid);
        chmod(path.fileSystemRepresentation, st.st_mode & 07777);
    }
    return YES;
}

static BOOL TMWriteBinaryPlistPreservingOwnership(id plist, NSString *path) {
    NSError *err = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:&err];
    if (!data) {
        NSLog(@"[tendiesd] could not serialize %@: %@", path, err);
        return NO;
    }
    return TMWriteDataPreservingOwnership(data, path);
}

- (NSString *)numericDescriptorIDInFolder:(NSString *)folder {
    NSString *descPath = [folder stringByAppendingPathComponent:kMarkerDescriptorID];
    NSString *raw = [NSString stringWithContentsOfFile:descPath encoding:NSUTF8StringEncoding error:nil];
    if (!raw) return nil;
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!TMPathHasIntegerContent(trimmed)) return nil;
    return trimmed;
}

/// Pocket Poster/Nugget-style rewrite: descriptor identifier (UTF-8 text),
/// userInfo's wallpaperRepresentingIdentifier (NSString, added when missing),
/// and Wallpaper.plist's top-level identifier (integer). Suggestion metadata,
/// gallery UUIDs, asset filenames, content directories, and nested asset
/// identifiers are handled by the collections normalizer below.
- (BOOL)rewriteIdentifiersInFolder:(NSString *)folder newID:(NSString *)newID {
    NSString *oldID = [self numericDescriptorIDInFolder:folder];
    if (!oldID) return YES; // Symbolic identifiers (Mercury/Unity) stay untouched.
    if (newID.length == 0 || !TMPathHasIntegerContent(newID)) return NO;

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *descPath = [folder stringByAppendingPathComponent:kMarkerDescriptorID];
    if (!TMWriteDataPreservingOwnership([newID dataUsingEncoding:NSUTF8StringEncoding], descPath)) {
        NSLog(@"[tendiesd] could not write %@", descPath);
        return NO;
    }

    NSNumber *numericID = @(newID.longLongValue);
    BOOL ok = YES;
    NSDirectoryEnumerator<NSString *> *enumerator = [fm enumeratorAtPath:folder];
    for (NSString *rel in enumerator) {
        NSString *full = [folder stringByAppendingPathComponent:rel];
        if (TMIsDirectory(full)) continue;
        NSString *name = full.lastPathComponent;
        if ([name isEqualToString:kMarkerUserInfo]) {
            id plist = TMReadPlist(full);
            if (![plist isKindOfClass:NSDictionary.class]) continue;
            NSMutableDictionary *dict = [plist mutableCopy];
            // WallpaperKit force-unwraps this key; a missing key traps, and
            // stock descriptors keep it as a string.
            dict[@"wallpaperRepresentingIdentifier"] = newID;
            if (!TMWriteBinaryPlistPreservingOwnership(dict, full)) ok = NO;
        } else if ([name isEqualToString:kMarkerWallpaper]) {
            id plist = TMReadPlist(full);
            if (![plist isKindOfClass:NSDictionary.class]) continue;
            NSMutableDictionary *dict = [plist mutableCopy];
            if (dict[@"identifier"] == nil) continue;
            dict[@"identifier"] = numericID;
            if (!TMWriteBinaryPlistPreservingOwnership(dict, full)) ok = NO;
        }
    }
    return ok;
}

#pragma mark - Collections descriptor normalization

/// Creates the empty Floating plane every working iOS 18 LayeredAnimation
/// descriptor carries beside its Background plane. Marble/ParameterizedCA
/// templates only ship one plane; converting them without a Floating plane
/// leaves PosterBoard unable to resolve the wallpaper.
- (BOOL)synthesizeFloatingPlaneInBundle:(NSString *)bundlePath
                      backgroundCAName:(NSString *)backgroundCAName
                          logicalClass:(NSString *)logicalClass
                               assetId:(NSString *)assetId
                          floatingName:(NSString **)floatingNameOut
                               changed:(BOOL *)changed
                                 error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *floatingName = nil;
    if (TMIsSafeComponent(assetId) && TMIsSafeComponent(logicalClass)) {
        floatingName = [NSString stringWithFormat:@"%@.Chip_Floating-%@.ca", assetId, logicalClass];
    }
    if (!TMIsSafeComponent(floatingName) && TMIsSafeComponent(backgroundCAName)) {
        NSString *derived = [backgroundCAName stringByReplacingOccurrencesOfString:@"_Background-"
                                                                        withString:@"_Floating-"];
        if (![derived isEqualToString:backgroundCAName] && TMIsSafeComponent(derived)) floatingName = derived;
    }
    if (!TMIsSafeComponent(floatingName)) {
        if (error) *error = TMError(7100, @"Could not derive a Floating plane name for %@", bundlePath.lastPathComponent);
        return NO;
    }

    NSString *floatingDir = [bundlePath stringByAppendingPathComponent:floatingName];
    NSError *dirErr = nil;
    if (![fm createDirectoryAtPath:floatingDir withIntermediateDirectories:YES attributes:nil error:&dirErr]) {
        if (error) *error = dirErr ?: TMError(7101, @"Could not create %@", floatingName);
        return NO;
    }
    uid_t uid; gid_t gid;
    TMGetOwner(bundlePath, &uid, &gid);
    chown(floatingDir.fileSystemRepresentation, uid, gid);
    chmod(floatingDir.fileSystemRepresentation, 0755);

    double width = 0, height = 0;
    NSString *backgroundMain = backgroundCAName.length ? [bundlePath stringByAppendingPathComponent:backgroundCAName] : nil;
    if (!backgroundMain || !TMReadCARootBounds(backgroundMain, &width, &height)) {
        if (!TMParseLogicalScreenClass(logicalClass, &width, &height)) {
            width = 414.0;
            height = 896.0;
        }
    }

    NSString *mainCAML = [NSString stringWithFormat:
        @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        @"<caml xmlns=\"http://www.apple.com/CoreAnimation/1.0\">\n"
        @"  <CALayer allowsEdgeAntialiasing=\"1\" allowsGroupOpacity=\"1\" bounds=\"0 0 %.3f %.3f\" contentsFormat=\"RGBA8\" cornerCurve=\"circular\" hidden=\"0\" name=\"_FLOATING\" position=\"%.3f %.3f\">\n"
        @"    <sublayers>\n"
        @"      <CALayer allowsEdgeAntialiasing=\"1\" allowsGroupOpacity=\"1\" anchorPoint=\"0 0\" bounds=\"0 0 0 0\" contentsFormat=\"RGBA8\" cornerCurve=\"circular\" name=\"_CENTER_FLOATING\" position=\"%.3f %.3f\"/>\n"
        @"    </sublayers>\n"
        @"%@"
        @"%@"
        @"  </CALayer>\n"
        @"</caml>\n",
        width, height, width / 2.0, height / 2.0, width / 2.0, height / 2.0,
        TMStandardStatesXML, TMStandardTransitionsXML];
    if (!TMWriteDataWithOwner([mainCAML dataUsingEncoding:NSUTF8StringEncoding],
                              [floatingDir stringByAppendingPathComponent:@"main.caml"], uid, gid, 0644)) {
        if (error) *error = TMError(7102, @"Could not write %@/main.caml", floatingName);
        return NO;
    }

    NSData *indexData = [NSPropertyListSerialization dataWithPropertyList:TMFullCAIndexPlist(width, height, YES)
                                                                   format:NSPropertyListXMLFormat_v1_0
                                                                  options:0
                                                                    error:nil];
    if (!TMWriteDataWithOwner(indexData, [floatingDir stringByAppendingPathComponent:@"index.xml"], uid, gid, 0644)) {
        if (error) *error = TMError(7103, @"Could not write %@/index.xml", floatingName);
        return NO;
    }

    NSString *assetManifest =
        @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        @"<caml xmlns=\"http://www.apple.com/CoreAnimation/1.0\">\n"
        @"  <MicaAssetManifest>\n"
        @"    <modules type=\"NSArray\"/>\n"
        @"  </MicaAssetManifest>\n"
        @"</caml>\n";
    if (!TMWriteDataWithOwner([assetManifest dataUsingEncoding:NSUTF8StringEncoding],
                              [floatingDir stringByAppendingPathComponent:@"assetManifest.caml"], uid, gid, 0644)) {
        if (error) *error = TMError(7104, @"Could not write %@/assetManifest.caml", floatingName);
        return NO;
    }

    if (floatingNameOut) *floatingNameOut = floatingName;
    if (changed) *changed = YES;
    NSLog(@"[tendiesd] synthesized Floating plane bundle=%@ plane=%@", bundlePath.lastPathComponent, floatingName);
    return YES;
}

- (BOOL)ensureFullCAIndexInDirectory:(NSString *)caDir
                  logicalScreenClass:(NSString *)logicalClass
                         forceRewrite:(BOOL)forceRewrite
                             changed:(BOOL *)changed
                               error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (!TMIsDirectory(caDir)) return YES;
    NSString *mainPath = [caDir stringByAppendingPathComponent:@"main.caml"];
    if (![fm fileExistsAtPath:mainPath]) return YES;

    NSString *indexPath = [caDir stringByAppendingPathComponent:@"index.xml"];
    id existing = TMReadPlist(indexPath);
    if (!forceRewrite && [existing isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = existing;
        id w = dict[@"documentWidth"];
        id h = dict[@"documentHeight"];
        BOOL hasDims = [w isKindOfClass:NSNumber.class] && [w doubleValue] > 0 &&
                       [h isKindOfClass:NSNumber.class] && [h doubleValue] > 0;
        if (hasDims && dict[@"assetManifest"] != nil && dict[@"rootDocument"] != nil &&
            dict[@"unitsInPixelsInPlayer"] != nil && dict[@"scalesToFitInPlayer"] != nil) {
            return YES; // Already a complete index; leave working descriptors untouched.
        }
    }

    double width = 0, height = 0;
    if (!TMReadCARootBounds(mainPath, &width, &height)) {
        if (!TMParseLogicalScreenClass(logicalClass, &width, &height)) return YES;
    }
    BOOL hasManifest = [fm fileExistsAtPath:[caDir stringByAppendingPathComponent:@"assetManifest.caml"]];
    NSDictionary *full = TMFullCAIndexPlist(width, height, hasManifest);
    NSError *serErr = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:full
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:&serErr];
    if (!data) {
        if (error) *error = serErr ?: TMError(7001, @"Could not serialize index.xml for %@", caDir.lastPathComponent);
        return NO;
    }
    if (!TMWriteDataPreservingOwnership(data, indexPath)) {
        if (error) *error = TMError(7002, @"Could not write %@", indexPath.lastPathComponent);
        return NO;
    }
    if (changed) *changed = YES;
    return YES;
}

/// Builds the standardized path set for every managed descriptor entry so the
/// stock-template scan never copies a galleryOptions archive from another
/// managed install (including one written by 1.4.11 from the wrong provider).
- (NSSet<NSString *> *)managedDescriptorPathsFromRecords:(NSArray *)records
                                          extensionsRoot:(NSString *)extRoot {
    NSMutableSet<NSString *> *paths = [NSMutableSet set];
    for (id recObj in records) {
        if (![recObj isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *record = recObj;
        NSArray *entries = [record[@"entries"] isKindOfClass:NSArray.class] ? record[@"entries"] : @[];
        for (id entryObj in entries) {
            if (![entryObj isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *entry = entryObj;
            NSString *ext = entry[@"extension"];
            NSString *folder = entry[@"folder"];
            if (![ext isKindOfClass:NSString.class] || ![folder isKindOfClass:NSString.class]) continue;
            if (!TMIsSafeExtension(ext) || !TMIsSafeComponent(folder)) continue;
            NSString *path = [[[extRoot stringByAppendingPathComponent:ext]
                               stringByAppendingPathComponent:@"descriptors"]
                              stringByAppendingPathComponent:folder];
            [paths addObject:path.stringByStandardizingPath];
        }
    }
    return paths;
}

/// Reads a complete galleryOptions archive from a stock descriptor in the
/// Collections extension only. The old scan walked every provider and grabbed
/// the first valid archive alphabetically — on iOS 18 that was EmojiPoster's
/// 760-byte `$null`-name archive, which Collections does not display.
- (NSData *)galleryOptionsTemplateDataInExtension:(NSString *)targetExt
                                        skipPaths:(NSSet<NSString *> *)skipPaths
                                   extensionsRoot:(NSString *)extRoot
                                 templateFolder:(NSString **)templateFolder {
    if (!TMIsDirectory(extRoot) || !TMIsSafeExtension(targetExt)) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *descDir = [[extRoot stringByAppendingPathComponent:targetExt]
                         stringByAppendingPathComponent:@"descriptors"];
    if (!TMIsDirectory(descDir)) return nil;
    NSArray<NSString *> *folders = [[fm contentsOfDirectoryAtPath:descDir error:nil]
                                    sortedArrayUsingSelector:@selector(compare:)] ?: @[];
    NSUInteger folderSeen = 0;
    for (NSString *folder in folders) {
        if (++folderSeen > 128 || [folder hasPrefix:@"."] || !TMIsSafeComponent(folder)) continue;
        NSString *path = [descDir stringByAppendingPathComponent:folder];
        if (!TMPathInside(path, descDir) || !TMIsDirectory(path)) continue;
        if ([skipPaths containsObject:path.stringByStandardizingPath]) continue;
        NSString *versionsDir = [path stringByAppendingPathComponent:@"versions"];
        NSArray<NSString *> *versions = TMNumericSubdirectories(versionsDir);
        NSUInteger versionSeen = 0;
        for (NSString *version in versions) {
            if (++versionSeen > 8) break;
            NSString *contents = [[versionsDir stringByAppendingPathComponent:version]
                                  stringByAppendingPathComponent:@"contents"];
            NSString *candidate = [contents stringByAppendingPathComponent:kMarkerGalleryOptions];
            NSData *data = [NSData dataWithContentsOfFile:candidate];
            if (TMIsCompleteGalleryOptionsData(data)) {
                if (templateFolder) *templateFolder = folder;
                return data;
            }
        }
    }
    return nil;
}

- (BOOL)ensureGalleryOptionsInContents:(NSString *)contentsDir
                      descriptorFolder:(NSString *)folder
                           displayName:(NSString *)displayName
                             skipPaths:(NSSet<NSString *> *)skipPaths
                        extensionsRoot:(NSString *)extRoot
                               changed:(BOOL *)changed
                                 error:(NSError **)error {
    NSString *path = [contentsDir stringByAppendingPathComponent:kMarkerGalleryOptions];
    NSData *existing = [NSData dataWithContentsOfFile:path];
    if (TMIsCompleteGalleryOptionsData(existing)) return YES;

    NSString *templateFolder = nil;
    NSData *template = [self galleryOptionsTemplateDataInExtension:kExtCollections
                                                         skipPaths:skipPaths
                                                    extensionsRoot:extRoot
                                                    templateFolder:&templateFolder];
    if (!template) {
        template = [self galleryOptionsTemplateDataInExtension:kExtCollectionsModern
                                                     skipPaths:skipPaths
                                                extensionsRoot:extRoot
                                                templateFolder:&templateFolder];
    }
    NSData *data = template ? TMGalleryOptionsDataWithDisplayName(template, displayName) : nil;
    NSString *source = templateFolder ? [NSString stringWithFormat:@"collections:%@", templateFolder] : @"embedded";
    if (!data) {
        data = TMDefaultGalleryOptionsData(displayName);
        source = @"embedded";
    }
    if (!data.length) {
        if (error) *error = TMError(7010, @"Could not serialize default galleryOptions for %@", folder.lastPathComponent);
        return NO;
    }
    uid_t uid; gid_t gid;
    TMGetOwner(contentsDir, &uid, &gid);
    if (!TMWriteDataWithOwner(data, path, uid, gid, 0644)) {
        if (error) *error = TMError(7011, @"Could not write galleryOptions in %@", folder.lastPathComponent);
        return NO;
    }
    if (changed) *changed = YES;
    NSInteger existingState = existing == nil ? 0 : (TMIsValidGalleryOptionsData(existing) ? 1 : 2);
    NSLog(@"[tendiesd] galleryOptions written folder=%@ display=%@ source=%@ bytes=%lu replaced=%ld",
          folder.lastPathComponent, displayName ?: @"Wallpaper", source,
          (unsigned long)data.length, (long)existingState);
    return YES;
}

/// Repairs a managed Collections descriptor into the shape PosterBoard expects
/// on iOS 18: string userInfo id, no template suggestion metadata / snapshots /
/// foreign-device supplements, versions/1, classic LayeredAnimation content
/// version, galleryOptions contents marker, or a full legacy conversion of
/// iOS 26 Marble/Lavender templates.
- (BOOL)normalizeCollectionsDescriptorAtPath:(NSString *)folder
                                 displayName:(NSString *)displayName
                         fallbackScreenClass:(NSString *)fallbackScreenClass
                                   skipPaths:(NSSet<NSString *> *)skipPaths
                              extensionsRoot:(NSString *)extRoot
                                     changed:(BOOL *)changed
                                       error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (!TMIsDirectory(folder)) return YES;
    NSString *descID = [self numericDescriptorIDInFolder:folder];
    if (!descID) return YES; // Symbolic IDs (Mercury/Unity/Photos) are not ours to rewrite.

    BOOL didChange = NO;

    // Template-only sidecars: duplicate Gallery UUIDs and RuntimeSnapshot /
    // homescreen supplements copied from another device poison Collections.
    NSArray<NSString *> *relPaths = [[fm subpathsAtPath:folder] sortedArrayUsingSelector:@selector(compare:)] ?: @[];
    NSUInteger scanned = 0;
    for (NSString *rel in relPaths) {
        if (++scanned > 30000) break;
        NSString *full = [folder stringByAppendingPathComponent:rel];
        NSString *name = full.lastPathComponent;
        BOOL junk = [name isEqualToString:kMarkerSuggestion] ||
                    [name isEqualToString:@"com.apple.posterkit.provider.contents.otherMetadata.plist"] ||
                    [name isEqualToString:@".DS_Store"] ||
                    ([name hasPrefix:@"RuntimeSnapshotMetadata-"] && [name hasSuffix:@".plist"]);
        if (!junk) continue;
        if ([fm removeItemAtPath:full error:nil]) didChange = YES;
    }
    NSString *macosx = [folder stringByAppendingPathComponent:@"__MACOSX"];
    if ([fm fileExistsAtPath:macosx] && [fm removeItemAtPath:macosx error:nil]) didChange = YES;

    NSString *versionsDir = [folder stringByAppendingPathComponent:@"versions"];
    NSArray<NSString *> *versionNames = TMIsDirectory(versionsDir) ? TMNumericSubdirectories(versionsDir) : @[];
    for (NSString *versionName in versionNames) {
        NSString *supp = [[versionsDir stringByAppendingPathComponent:versionName] stringByAppendingPathComponent:@"supplements"];
        if ([fm fileExistsAtPath:supp] && [fm removeItemAtPath:supp error:nil]) didChange = YES;
    }

    BOOL hasModernizableShape = NO;
    for (NSString *versionName in TMNumericSubdirectories(versionsDir)) {
        NSString *contents = [[versionsDir stringByAppendingPathComponent:versionName] stringByAppendingPathComponent:@"contents"];
        for (NSString *bundle in TMWallpaperBundlesInContents(contents)) {
            id plist = TMReadPlist([bundle stringByAppendingPathComponent:kMarkerWallpaper]);
            if (![plist isKindOfClass:NSDictionary.class]) continue;
            if (!TMIsStockLiveOrStillWallpaper(plist)) {
                hasModernizableShape = YES;
                break;
            }
        }
        if (hasModernizableShape) break;
    }

    BOOL hasV0 = [versionNames containsObject:@"0"];
    BOOL hasV1 = [versionNames containsObject:@"1"];
    if (hasModernizableShape && hasV0 && !hasV1) {
        NSString *src = [versionsDir stringByAppendingPathComponent:@"0"];
        NSString *dst = [versionsDir stringByAppendingPathComponent:@"1"];
        NSError *mvErr = nil;
        if (![fm moveItemAtPath:src toPath:dst error:&mvErr]) {
            if (error) *error = mvErr ?: TMError(7003, @"Could not promote versions/0 to versions/1 in %@", folder.lastPathComponent);
            return NO;
        }
        didChange = YES;
        NSLog(@"[tendiesd] normalized versions/0 -> versions/1 folder=%@", folder.lastPathComponent);
    }

    for (NSString *versionName in (TMIsDirectory(versionsDir) ? TMNumericSubdirectories(versionsDir) : @[])) {
        NSString *versionDir = [versionsDir stringByAppendingPathComponent:versionName];
        NSString *contentsDir = [versionDir stringByAppendingPathComponent:@"contents"];
        if (!TMIsDirectory(contentsDir)) continue;

        BOOL galleryChanged = NO;
        NSError *galleryErr = nil;
        if (![self ensureGalleryOptionsInContents:contentsDir
                               descriptorFolder:folder
                                    displayName:displayName
                                      skipPaths:skipPaths
                                 extensionsRoot:extRoot
                                        changed:&galleryChanged
                                          error:&galleryErr]) {
            if (error) *error = galleryErr ?: TMError(7012, @"Could not ensure galleryOptions in %@", folder.lastPathComponent);
            return NO;
        }
        if (galleryChanged) didChange = YES;

        for (NSString *bundlePath in TMWallpaperBundlesInContents(contentsDir)) {
            NSString *wpPath = [bundlePath stringByAppendingPathComponent:kMarkerWallpaper];
            id plist = TMReadPlist(wpPath);
            if (![plist isKindOfClass:NSDictionary.class]) continue;
            NSMutableDictionary *wp = [plist mutableCopy];
            BOOL stockFlat = TMIsStockLiveOrStillWallpaper(wp);
            BOOL modern = !stockFlat && TMIsModernWallpaperShape(wp);
            BOOL wpChanged = NO;
            BOOL convertedModern = NO;
            BOOL repairedFloating = NO;
            NSString *currentBundlePath = bundlePath;
            NSString *newBundleName = nil;

            if (modern) {
                id assetsObj = wp[@"assets"];
                NSMutableDictionary *assets = [assetsObj isKindOfClass:NSDictionary.class]
                    ? [assetsObj mutableCopy] : [NSMutableDictionary dictionary];
                id lockObj = assets[@"lockAndHome"];
                if (![lockObj isKindOfClass:NSDictionary.class]) {
                    for (id groupKey in assets) {
                        if ([assets[groupKey] isKindOfClass:NSDictionary.class]) { lockObj = assets[groupKey]; break; }
                    }
                }
                NSMutableDictionary *lock = [lockObj isKindOfClass:NSDictionary.class]
                    ? [lockObj mutableCopy] : [NSMutableDictionary dictionary];
                NSString *variantKey = nil;
                if ([lock[@"default"] isKindOfClass:NSDictionary.class]) {
                    variantKey = @"default";
                } else {
                    for (id key in lock) {
                        if ([lock[key] isKindOfClass:NSDictionary.class]) { variantKey = key; break; }
                    }
                }
                NSDictionary *variant = variantKey ? lock[variantKey] : nil;
                if (!variant) {
                    modern = NO;
                } else {
                    BOOL singleVariant = (lock.count == 1);
                    NSString *caName = nil;
                    id assetName = variant[@"assetFileName"];
                    if ([assetName isKindOfClass:NSString.class] && TMIsSafeComponent(assetName) &&
                        TMIsDirectory([currentBundlePath stringByAppendingPathComponent:assetName])) {
                        caName = assetName;
                    }
                    if (!caName) {
                        for (NSString *child in ([fm contentsOfDirectoryAtPath:currentBundlePath error:nil] ?: @[])) {
                            if (![child hasSuffix:@".ca"]) continue;
                            if (TMIsDirectory([currentBundlePath stringByAppendingPathComponent:child])) { caName = child; break; }
                        }
                    }
                    NSString *logicalClass = [wp[@"logicalScreenClass"] isKindOfClass:NSString.class] &&
                                             TMIsValidScreenClass(wp[@"logicalScreenClass"])
                        ? wp[@"logicalScreenClass"] : (TMIsValidScreenClass(fallbackScreenClass) ? fallbackScreenClass : nil);
                    NSString *assetId = TMNumericToken(variant[@"identifier"]) ?:
                                        TMNumericToken(wp[@"identifier"]) ?: descID;
                    NSString *newCAName = caName;
                    if (caName && logicalClass && assetId) {
                        NSString *bn = [NSString stringWithFormat:@"%@.Chip-%@.wallpaper", assetId, logicalClass];
                        NSString *cn = [NSString stringWithFormat:@"%@.Chip_Background-%@.ca", assetId, logicalClass];
                        if (TMIsSafeComponent(bn) && TMIsSafeComponent(cn)) {
                            newBundleName = bn;
                            newCAName = cn;
                        }
                    }
                    if (caName && ![newCAName isEqualToString:caName]) {
                        NSString *src = [currentBundlePath stringByAppendingPathComponent:caName];
                        NSString *dst = [currentBundlePath stringByAppendingPathComponent:newCAName];
                        if ([fm fileExistsAtPath:dst]) [fm removeItemAtPath:dst error:nil];
                        NSError *mvErr = nil;
                        if (![fm moveItemAtPath:src toPath:dst error:&mvErr]) {
                            if (error) *error = mvErr ?: TMError(7004, @"Could not rename %@ in %@", caName, folder.lastPathComponent);
                            return NO;
                        }
                        didChange = YES;
                    }

                    NSMutableDictionary *newVariant = [variant mutableCopy];
                    [newVariant removeObjectForKey:@"assetFileName"];
                    [newVariant removeObjectForKey:@"foregroundAnimationFileName"];
                    [newVariant removeObjectForKey:@"foregroundAnimationFileNameKey"];
                    [newVariant removeObjectForKey:@"floatingAnimationFileName"];
                    [newVariant removeObjectForKey:@"floatingAnimationFileNameKey"];
                    newVariant[@"type"] = @"LayeredAnimation";
                    if (newCAName.length) newVariant[@"backgroundAnimationFileName"] = newCAName;
                    if (newVariant[@"identifier"] == nil) newVariant[@"identifier"] = @(descID.longLongValue);
                    if (singleVariant && displayName.length) newVariant[@"name"] = displayName;

                    NSString *floatingName = nil;
                    BOOL synthChanged = NO;
                    if (newCAName.length) {
                        if (![self synthesizeFloatingPlaneInBundle:currentBundlePath
                                                 backgroundCAName:newCAName
                                                     logicalClass:logicalClass
                                                          assetId:assetId
                                                     floatingName:&floatingName
                                                          changed:&synthChanged
                                                            error:error]) {
                            return NO;
                        }
                    }
                    if (floatingName.length) newVariant[@"floatingAnimationFileNameKey"] = floatingName;
                    lock[variantKey] = newVariant;
                    assets[@"lockAndHome"] = lock;
                    wp[@"assets"] = assets;
                    wp[@"version"] = @1;
                    wp[@"contentVersion"] = @2.01;
                    wp[@"family"] = @"Chip";
                    wp[@"appearanceAware"] = @YES;
                    if (wp[@"preferredProminentColor"] == nil) wp[@"preferredProminentColor"] = TMDefaultProminentColor();
                    [wp removeObjectForKey:@"wantsDeviceMotion"];
                    [wp removeObjectForKey:@"assetFileName"];
                    if (displayName.length) wp[@"name"] = displayName;
                    wpChanged = YES;
                    convertedModern = YES;
                }
            } else if (!stockFlat) {
                if (displayName.length && ![wp[@"name"] isEqual:displayName]) {
                    wp[@"name"] = displayName;
                    wpChanged = YES;
                }
                if (displayName.length && [wp[@"assets"] isKindOfClass:NSDictionary.class]) {
                    NSMutableDictionary *assets = [wp[@"assets"] mutableCopy];
                    BOOL assetsChanged = NO;
                    for (id groupKey in assets) {
                        id groupObj = assets[groupKey];
                        if (![groupObj isKindOfClass:NSDictionary.class]) continue;
                        NSDictionary *group = groupObj;
                        if (group.count != 1) continue;
                        id variantKey = group.allKeys.firstObject;
                        id variant = group[variantKey];
                        if (![variant isKindOfClass:NSDictionary.class]) continue;
                        if ([variant[@"name"] isEqual:displayName]) continue;
                        NSMutableDictionary *newVariant = [variant mutableCopy];
                        newVariant[@"name"] = displayName;
                        NSMutableDictionary *newGroup = [group mutableCopy];
                        newGroup[variantKey] = newVariant;
                        assets[groupKey] = newGroup;
                        assetsChanged = YES;
                    }
                    if (assetsChanged) {
                        wp[@"assets"] = assets;
                        wpChanged = YES;
                    }
                }
                if ([versionName isEqualToString:@"1"] && wp[@"contentVersion"] == nil) {
                    wp[@"contentVersion"] = @2.01;
                    wpChanged = YES;
                }
                NSDictionary *wpAssets = [wp[@"assets"] isKindOfClass:NSDictionary.class] ? wp[@"assets"] : nil;
                if (wpAssets) {
                    NSString *logicalClass = [wp[@"logicalScreenClass"] isKindOfClass:NSString.class] &&
                                             TMIsValidScreenClass(wp[@"logicalScreenClass"])
                        ? wp[@"logicalScreenClass"] : (TMIsValidScreenClass(fallbackScreenClass) ? fallbackScreenClass : nil);
                    NSMutableDictionary *assets = [wpAssets mutableCopy];
                    BOOL assetsChanged = NO;
                    for (id groupKey in wpAssets) {
                        id groupObj = wpAssets[groupKey];
                        if (![groupObj isKindOfClass:NSDictionary.class]) continue;
                        NSDictionary *group = groupObj;
                        NSMutableDictionary *newGroup = [group mutableCopy];
                        BOOL groupChanged = NO;
                        for (id variantKey in group) {
                            id variantObj = group[variantKey];
                            if (![variantObj isKindOfClass:NSDictionary.class]) continue;
                            NSDictionary *variant = variantObj;
                            if (![variant[@"type"] isEqual:@"LayeredAnimation"]) continue;
                            if (TMVariantHasValidFloatingPlane(currentBundlePath, variant)) continue;
                            NSString *bgCAName = TMBackgroundCANameForVariant(currentBundlePath, variant);
                            if (!bgCAName.length) continue;
                            NSString *assetId = TMNumericToken(variant[@"identifier"]) ?:
                                                TMNumericToken(wp[@"identifier"]) ?: descID;
                            NSString *floatingName = nil;
                            BOOL synthChanged = NO;
                            if (![self synthesizeFloatingPlaneInBundle:currentBundlePath
                                                     backgroundCAName:bgCAName
                                                         logicalClass:logicalClass
                                                              assetId:assetId
                                                         floatingName:&floatingName
                                                              changed:&synthChanged
                                                                error:error]) {
                                return NO;
                            }
                            if (floatingName.length) {
                                NSMutableDictionary *newVariant = [variant mutableCopy];
                                newVariant[@"floatingAnimationFileNameKey"] = floatingName;
                                newGroup[variantKey] = newVariant;
                                groupChanged = YES;
                                repairedFloating = YES;
                            }
                        }
                        if (groupChanged) {
                            assets[groupKey] = newGroup;
                            assetsChanged = YES;
                        }
                    }
                    if (assetsChanged) {
                        wp[@"assets"] = assets;
                        wpChanged = YES;
                    }
                }
                if (repairedFloating) {
                    wp[@"appearanceAware"] = @YES;
                    if (wp[@"preferredProminentColor"] == nil) wp[@"preferredProminentColor"] = TMDefaultProminentColor();
                    wpChanged = YES;
                }
            } else {
                if (displayName.length && ![wp[@"name"] isEqual:displayName]) {
                    wp[@"name"] = displayName;
                    wpChanged = YES;
                }
            }

            if (wpChanged) {
                if (!TMWriteBinaryPlistPreservingOwnership(wp, wpPath)) {
                    if (error) *error = TMError(7005, @"Could not write %@ in %@", kMarkerWallpaper, folder.lastPathComponent);
                    return NO;
                }
                didChange = YES;
            }

            if (newBundleName.length && ![newBundleName isEqualToString:currentBundlePath.lastPathComponent]) {
                NSString *dst = [contentsDir stringByAppendingPathComponent:newBundleName];
                if ([fm fileExistsAtPath:dst]) [fm removeItemAtPath:dst error:nil];
                NSError *mvErr = nil;
                if (![fm moveItemAtPath:currentBundlePath toPath:dst error:&mvErr]) {
                    if (error) *error = mvErr ?: TMError(7006, @"Could not rename wallpaper bundle in %@", folder.lastPathComponent);
                    return NO;
                }
                currentBundlePath = dst;
                didChange = YES;
                NSLog(@"[tendiesd] converted modern template to LayeredAnimation folder=%@ bundle=%@",
                      folder.lastPathComponent, newBundleName);
            }

            if (!stockFlat) {
                BOOL backportChanged = NO;
                if (!TMBackportParameterizedPlanesInWallpaperBundle(currentBundlePath, folder.lastPathComponent,
                                                                    &backportChanged, error)) {
                    return NO;
                }
                if (backportChanged) didChange = YES;
                BOOL canonicalRepair = convertedModern || repairedFloating || backportChanged;
                NSString *logicalClass = [wp[@"logicalScreenClass"] isKindOfClass:NSString.class] &&
                                         TMIsValidScreenClass(wp[@"logicalScreenClass"])
                    ? wp[@"logicalScreenClass"] : (TMIsValidScreenClass(fallbackScreenClass) ? fallbackScreenClass : nil);
                for (NSString *child in ([fm contentsOfDirectoryAtPath:currentBundlePath error:nil] ?: @[])) {
                    if (![child hasSuffix:@".ca"]) continue;
                    NSString *caDir = [currentBundlePath stringByAppendingPathComponent:child];
                    if (!TMIsDirectory(caDir)) continue;
                    BOOL caChanged = NO;
                    NSError *caErr = nil;
                    if (![self ensureFullCAIndexInDirectory:caDir logicalScreenClass:logicalClass
                                               forceRewrite:canonicalRepair
                                                    changed:&caChanged error:&caErr]) {
                        if (error) *error = caErr ?: TMError(7007, @"Could not repair %@ index.xml", child);
                        return NO;
                    }
                    if (caChanged) didChange = YES;
                    BOOL glassChanged = NO;
                    if (!TMStripLiquidGlassFromMainCAMLPreservingOwnership([caDir stringByAppendingPathComponent:@"main.caml"], &glassChanged)) {
                        if (error) *error = TMError(7013, @"Could not sanitize %@/main.caml Liquid Glass nodes", child);
                        return NO;
                    }
                    if (glassChanged) didChange = YES;
                    if (canonicalRepair) {
                        BOOL stateChanged = NO;
                        if (!TMEnsureStandardStatesInMainCAMLPreservingOwnership([caDir stringByAppendingPathComponent:@"main.caml"], &stateChanged)) {
                            if (error) *error = TMError(7009, @"Could not repair %@/main.caml states", child);
                            return NO;
                        }
                        if (stateChanged) didChange = YES;
                    }
                }
                BOOL occluderChanged = NO;
                NSError *occluderErr = nil;
                if (!TMMoveOpaqueFloatingLayersInWallpaperBundle(currentBundlePath, folder.lastPathComponent,
                                                                  &occluderChanged, &occluderErr)) {
                    if (error) *error = occluderErr ?: TMError(7014, @"Could not relocate Floating backdrop layer");
                    return NO;
                }
                if (occluderChanged) didChange = YES;
            }
        }

        // userInfo lives beside the wallpaper bundle(s) for each version.
        NSArray<NSString *> *bundles = TMWallpaperBundlesInContents(contentsDir);
        NSString *userInfoPath = [contentsDir stringByAppendingPathComponent:kMarkerUserInfo];
        id uiObj = TMReadPlist(userInfoPath);
        NSMutableDictionary *ui = [uiObj isKindOfClass:NSDictionary.class] ? [uiObj mutableCopy] : nil;
        BOOL uiChanged = NO;
        if (!ui && bundles.count > 0) {
            ui = [NSMutableDictionary dictionary];
            ui[@"posterEnvironmentOverrides"] = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
            uiChanged = YES;
            didChange = YES;
        }
        if (ui) {
            id existingID = ui[@"wallpaperRepresentingIdentifier"];
            if (![existingID isKindOfClass:NSString.class] || ![existingID isEqualToString:descID]) {
                ui[@"wallpaperRepresentingIdentifier"] = descID;
                uiChanged = YES;
            }
            if (bundles.count == 1) {
                NSString *bundleName = bundles.firstObject.lastPathComponent;
                if (![ui[@"wallpaperRepresentingFileName"] isEqual:bundleName]) {
                    ui[@"wallpaperRepresentingFileName"] = bundleName;
                    uiChanged = YES;
                }
            }
            if (uiChanged) {
                if (!TMWriteBinaryPlistPreservingOwnership(ui, userInfoPath)) {
                    if (error) *error = TMError(7008, @"Could not write userInfo in %@", folder.lastPathComponent);
                    return NO;
                }
                uid_t uid; gid_t gid;
                TMGetOwner(folder, &uid, &gid);
                chown(userInfoPath.fileSystemRepresentation, uid, gid);
                chmod(userInfoPath.fileSystemRepresentation, 0644);
                didChange = YES;
            }
        }
    }

    if (changed) *changed = didChange;
    return YES;
}

/// Applies the opaque Floating-plane relocation to the per-poster
/// configuration copies PosterBoard actually renders. Normalizing a descriptor
/// alone does not update an already-selected configuration (Checkr1n's clock
/// stayed hidden until its configuration copy was fixed too).
- (BOOL)relocateOpaqueFloatingBackdropsInConfigurationsForRecords:(NSArray *)records
                                                   extensionsRoot:(NSString *)extRoot
                                                          changed:(BOOL *)changed
                                                            error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (!TMIsDirectory(extRoot)) return YES;
    NSMutableSet<NSString *> *managedIDs = [NSMutableSet set];
    NSMutableSet<NSString *> *managedExtensions = [NSMutableSet set];
    for (id recObj in records) {
        if (![recObj isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *record = recObj;
        NSArray *entries = [record[@"entries"] isKindOfClass:NSArray.class] ? record[@"entries"] : @[];
        for (id entryObj in entries) {
            if (![entryObj isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *entry = entryObj;
            NSString *ext = entry[@"extension"];
            NSString *folder = entry[@"folder"];
            if (![ext isKindOfClass:NSString.class] || ![folder isKindOfClass:NSString.class]) continue;
            if (!TMIsSafeExtension(ext) || !TMIsSafeComponent(folder)) continue;
            [managedExtensions addObject:ext];
            NSString *descPath = [[[extRoot stringByAppendingPathComponent:ext]
                                   stringByAppendingPathComponent:@"descriptors"]
                                  stringByAppendingPathComponent:folder];
            if (!TMPathInside(descPath, extRoot) || !TMIsDirectory(descPath)) continue;
            NSString *raw = [NSString stringWithContentsOfFile:
                             [descPath stringByAppendingPathComponent:kMarkerDescriptorID]
                                                       encoding:NSUTF8StringEncoding error:nil];
            NSString *token = TMNumericToken(raw);
            if (token) {
                [managedIDs addObject:token];
                continue;
            }
            NSString *versionsDir = [descPath stringByAppendingPathComponent:@"versions"];
            for (NSString *ver in TMNumericSubdirectories(versionsDir)) {
                NSString *contentsDir = [[versionsDir stringByAppendingPathComponent:ver]
                                         stringByAppendingPathComponent:@"contents"];
                id ui = TMReadPlist([contentsDir stringByAppendingPathComponent:kMarkerUserInfo]);
                if ([ui isKindOfClass:NSDictionary.class]) {
                    token = TMNumericToken(((NSDictionary *)ui)[@"wallpaperRepresentingIdentifier"]);
                    if (token) { [managedIDs addObject:token]; break; }
                }
                for (NSString *bundle in TMWallpaperBundlesInContents(contentsDir)) {
                    id wp = TMReadPlist([bundle stringByAppendingPathComponent:kMarkerWallpaper]);
                    if (![wp isKindOfClass:NSDictionary.class]) continue;
                    token = TMNumericToken(((NSDictionary *)wp)[@"identifier"]);
                    if (token) { [managedIDs addObject:token]; break; }
                }
                if (token) break;
            }
        }
    }
    if (managedIDs.count == 0) return YES;

    BOOL didChange = NO;
    NSArray<NSString *> *extensions = [[fm contentsOfDirectoryAtPath:extRoot error:nil]
                                       sortedArrayUsingSelector:@selector(compare:)] ?: @[];
    NSUInteger extSeen = 0;
    for (NSString *ext in extensions) {
        if (++extSeen > 128 || [ext hasPrefix:@"."] || !TMIsSafeExtension(ext)) continue;
        if (![managedExtensions containsObject:ext]) continue;
        NSString *configsRoot = [[extRoot stringByAppendingPathComponent:ext]
                                 stringByAppendingPathComponent:@"configurations"];
        if (!TMIsDirectory(configsRoot)) continue;
        NSArray<NSString *> *configFolders = [[fm contentsOfDirectoryAtPath:configsRoot error:nil]
                                              sortedArrayUsingSelector:@selector(compare:)] ?: @[];
        NSUInteger configSeen = 0;
        for (NSString *cfg in configFolders) {
            if (++configSeen > 256 || [cfg hasPrefix:@"."] || !TMIsSafeComponent(cfg)) continue;
            NSString *cfgPath = [configsRoot stringByAppendingPathComponent:cfg];
            if (!TMPathInside(cfgPath, configsRoot) || !TMIsDirectory(cfgPath)) continue;
            NSString *versionsDir = [cfgPath stringByAppendingPathComponent:@"versions"];
            NSArray<NSString *> *versions = TMNumericSubdirectories(versionsDir);
            NSUInteger versionSeen = 0;
            for (NSString *ver in versions) {
                if (++versionSeen > 16) break;
                NSString *contentsDir = [[versionsDir stringByAppendingPathComponent:ver]
                                         stringByAppendingPathComponent:@"contents"];
                if (!TMIsDirectory(contentsDir)) continue;
                NSArray<NSString *> *bundles = TMWallpaperBundlesInContents(contentsDir);
                if (bundles.count == 0) continue;
                BOOL managed = NO;
                id ui = TMReadPlist([contentsDir stringByAppendingPathComponent:kMarkerUserInfo]);
                if ([ui isKindOfClass:NSDictionary.class]) {
                    NSString *tok = TMNumericToken(((NSDictionary *)ui)[@"wallpaperRepresentingIdentifier"]);
                    if (tok && [managedIDs containsObject:tok]) managed = YES;
                }
                if (!managed) {
                    for (NSString *bundle in bundles) {
                        id wp = TMReadPlist([bundle stringByAppendingPathComponent:kMarkerWallpaper]);
                        if (![wp isKindOfClass:NSDictionary.class]) continue;
                        NSString *tok = TMNumericToken(((NSDictionary *)wp)[@"identifier"]);
                        if (tok && [managedIDs containsObject:tok]) { managed = YES; break; }
                    }
                }
                if (!managed) continue;
                NSString *label = [NSString stringWithFormat:@"configuration=%@", cfg];
                for (NSString *bundle in bundles) {
                    BOOL bundleChanged = NO;
                    if (!TMBackportParameterizedPlanesInWallpaperBundle(bundle, label, &bundleChanged, error)) {
                        return NO;
                    }
                    if (!TMMoveOpaqueFloatingLayersInWallpaperBundle(bundle, label, &bundleChanged, error)) return NO;
                    if (bundleChanged) didChange = YES;
                }
            }
        }
    }
    if (changed) *changed = didChange;
    return YES;
}

- (NSMutableSet<NSString *> *)collectDescriptorIdentifiersInExtensionsRoot:(NSString *)extRoot {
    NSMutableSet<NSString *> *ids = [NSMutableSet set];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *extensions = [fm contentsOfDirectoryAtPath:extRoot error:nil];
    for (NSString *ext in extensions) {
        if (!TMIsSafeExtension(ext)) continue;
        NSString *descDir = [[extRoot stringByAppendingPathComponent:ext] stringByAppendingPathComponent:@"descriptors"];
        if (!TMIsDirectory(descDir)) continue;
        NSArray<NSString *> *folders = [fm contentsOfDirectoryAtPath:descDir error:nil];
        for (NSString *folder in folders) {
            if ([folder hasPrefix:@"."] || !TMIsSafeComponent(folder)) continue;
            NSString *marker = [[descDir stringByAppendingPathComponent:folder]
                                stringByAppendingPathComponent:kMarkerDescriptorID];
            NSString *raw = [NSString stringWithContentsOfFile:marker encoding:NSUTF8StringEncoding error:nil];
            if (!raw) continue;
            NSString *token = TMNumericToken(raw);
            if (token) [ids addObject:token];
        }
    }
    return ids;
}

/// Five-digit identifier in 10000..99999, matching Pocket Poster/Nugget, never
/// colliding with any numeric descriptor ID already on the device.
- (NSString *)freshDescriptorIDAvoiding:(NSSet<NSString *> *)usedIDs {
    for (int attempt = 0; attempt < 1000; attempt++) {
        uint32_t value = 10000u + arc4random_uniform(90000u);
        NSString *candidate = [NSString stringWithFormat:@"%u", value];
        if (![usedIDs containsObject:candidate]) return candidate;
    }
    uint32_t start = arc4random_uniform(90000u);
    for (uint32_t i = 0; i < 90000u; i++) {
        uint32_t value = 10000u + (start + i) % 90000u;
        NSString *candidate = [NSString stringWithFormat:@"%u", value];
        if (![usedIDs containsObject:candidate]) return candidate;
    }
    return nil;
}

static NSString *TMContentsDisplayName(NSString *contentsDir) {
    NSUInteger seen = 0;
    for (NSString *bundle in TMWallpaperBundlesInContents(contentsDir)) {
        if (++seen > 32) break;
        id plist = TMReadPlist([bundle stringByAppendingPathComponent:kMarkerWallpaper]);
        if (![plist isKindOfClass:NSDictionary.class]) continue;
        id name = ((NSDictionary *)plist)[@"name"];
        if (![name isKindOfClass:NSString.class]) continue;
        NSString *trimmed = [(NSString *)name stringByTrimmingCharactersInSet:
                             NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length) return trimmed;
    }
    return nil;
}

static NSArray<NSString *> *TMContentsBundleNames(NSString *contentsDir) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSUInteger seen = 0;
    for (NSString *bundle in TMWallpaperBundlesInContents(contentsDir)) {
        if (++seen > 32) break;
        NSString *name = bundle.lastPathComponent;
        if (name.length) [names addObject:name];
    }
    return names;
}

static NSString *TMLatestContentsDirectory(NSString *versionedFolder) {
    NSString *versionsDir = [versionedFolder stringByAppendingPathComponent:@"versions"];
    NSArray<NSString *> *versions = TMNumericSubdirectories(versionsDir);
    NSString *best = nil;
    NSInteger bestValue = -1;
    NSUInteger seen = 0;
    for (NSString *version in versions) {
        if (++seen > 16) break;
        NSInteger value = version.integerValue;
        if (value > bestValue) {
            bestValue = value;
            best = version;
        }
    }
    if (!best) return nil;
    NSString *contents = [[versionsDir stringByAppendingPathComponent:best]
                          stringByAppendingPathComponent:@"contents"];
    return TMIsDirectory(contents) ? contents : nil;
}

static NSUInteger TMChownTreeBounded(NSString *root, uid_t uid, gid_t gid, NSUInteger maxEntries) {
    if (!root.length) return 0;
    lchown(root.fileSystemRepresentation, uid, gid);
    NSUInteger seen = 0;
    NSDirectoryEnumerator<NSString *> *enumerator = [NSFileManager.defaultManager enumeratorAtPath:root];
    for (NSString *rel in enumerator) {
        if (++seen > maxEntries) break;
        NSString *full = [root stringByAppendingPathComponent:rel];
        lchown(full.fileSystemRepresentation, uid, gid);
    }
    return seen;
}

/// Refreshes selected configuration copies whose descriptor identifier is no
/// longer installed. A remove/reinstall gives a pack a new descriptor folder
/// and new 5-digit id, while PosterBoard keeps rendering the old configuration
/// copy until it is repointed. Match by extension, wallpaper display name and
/// bundle set; touch only a single unambiguous candidate.
- (BOOL)refreshStaleConfigurationsForRecords:(NSArray *)records
                              extensionsRoot:(NSString *)extRoot
                                     changed:(BOOL *)changed
                                       error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (!TMIsDirectory(extRoot)) return YES;

    NSArray<NSString *> *extensions = [[fm contentsOfDirectoryAtPath:extRoot error:nil]
                                       sortedArrayUsingSelector:@selector(compare:)] ?: @[];
    NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *descriptorIDsByExtension =
        [NSMutableDictionary dictionary];
    NSUInteger extSeen = 0;
    for (NSString *ext in extensions) {
        if (++extSeen > 128) break;
        if ([ext hasPrefix:@"."] || !TMIsSafeExtension(ext)) continue;
        NSString *descDir = [[extRoot stringByAppendingPathComponent:ext]
                             stringByAppendingPathComponent:@"descriptors"];
        if (!TMIsDirectory(descDir)) continue;
        NSMutableSet<NSString *> *ids = [NSMutableSet set];
        NSArray<NSString *> *folders = [[fm contentsOfDirectoryAtPath:descDir error:nil]
                                        sortedArrayUsingSelector:@selector(compare:)] ?: @[];
        NSUInteger folderSeen = 0;
        for (NSString *folder in folders) {
            if (++folderSeen > 1024) break;
            if ([folder hasPrefix:@"."] || !TMIsSafeComponent(folder)) continue;
            NSString *descPath = [descDir stringByAppendingPathComponent:folder];
            if (!TMPathInside(descPath, descDir) || !TMIsDirectory(descPath)) continue;
            NSString *token = [self numericDescriptorIDInFolder:descPath];
            if (token) [ids addObject:token];
        }
        descriptorIDsByExtension[ext] = ids;
    }

    NSMutableArray<NSDictionary *> *managed = [NSMutableArray array];
    NSUInteger recordSeen = 0;
    for (id recObj in records) {
        if (++recordSeen > 512) break;
        if (![recObj isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *record = recObj;
        NSArray *entries = [record[@"entries"] isKindOfClass:NSArray.class] ? record[@"entries"] : @[];
        NSUInteger entrySeen = 0;
        for (id entryObj in entries) {
            if (++entrySeen > 64) break;
            if (![entryObj isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *entry = entryObj;
            NSString *ext = entry[@"extension"];
            NSString *folder = entry[@"folder"];
            if (![ext isKindOfClass:NSString.class] || ![folder isKindOfClass:NSString.class]) continue;
            if (!TMIsSafeExtension(ext) || !TMIsSafeComponent(folder)) continue;
            NSString *descDir = [[extRoot stringByAppendingPathComponent:ext]
                                 stringByAppendingPathComponent:@"descriptors"];
            NSString *descPath = [descDir stringByAppendingPathComponent:folder];
            if (!TMPathInside(descPath, descDir) || !TMIsDirectory(descPath)) continue;
            NSString *token = [self numericDescriptorIDInFolder:descPath];
            if (!token) continue;
            NSString *contents = TMLatestContentsDirectory(descPath);
            if (!contents) continue;
            NSString *name = TMContentsDisplayName(contents);
            if (!name.length) continue;
            [managed addObject:@{
                @"ext": ext,
                @"folder": folder,
                @"id": token,
                @"contents": contents,
                @"name": name,
                @"bundles": TMContentsBundleNames(contents)
            }];
        }
    }

    BOOL didChange = NO;
    for (NSString *ext in extensions) {
        if ([ext hasPrefix:@"."] || !TMIsSafeExtension(ext)) continue;
        NSSet<NSString *> *installedIDs = descriptorIDsByExtension[ext];
        if (!installedIDs) continue;
        NSString *configsRoot = [[extRoot stringByAppendingPathComponent:ext]
                                 stringByAppendingPathComponent:@"configurations"];
        if (!TMIsDirectory(configsRoot)) continue;
        NSArray<NSString *> *configFolders = [[fm contentsOfDirectoryAtPath:configsRoot error:nil]
                                              sortedArrayUsingSelector:@selector(compare:)] ?: @[];
        NSUInteger configSeen = 0;
        for (NSString *cfg in configFolders) {
            if (++configSeen > 256) break;
            if ([cfg hasPrefix:@"."] || !TMIsSafeComponent(cfg)) continue;
            NSString *cfgPath = [configsRoot stringByAppendingPathComponent:cfg];
            if (!TMPathInside(cfgPath, configsRoot) || !TMIsDirectory(cfgPath)) continue;
            NSString *markerPath = [cfgPath stringByAppendingPathComponent:kMarkerDescriptorID];
            NSString *raw = [NSString stringWithContentsOfFile:markerPath
                                                      encoding:NSUTF8StringEncoding error:nil];
            NSString *oldID = TMNumericToken(raw);
            if (!oldID) continue;
            if ([installedIDs containsObject:oldID]) continue;

            NSString *versionsDir = [cfgPath stringByAppendingPathComponent:@"versions"];
            NSArray<NSString *> *cfgVersions = TMNumericSubdirectories(versionsDir);
            NSString *contentsDir = nil;
            if ([cfgVersions containsObject:@"0"]) {
                contentsDir = [[versionsDir stringByAppendingPathComponent:@"0"]
                               stringByAppendingPathComponent:@"contents"];
            } else {
                contentsDir = TMLatestContentsDirectory(cfgPath);
            }
            if (!TMIsDirectory(contentsDir)) continue;
            NSString *oldName = TMContentsDisplayName(contentsDir);
            if (!oldName.length) continue;

            NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
            for (NSDictionary *candidate in managed) {
                if (![candidate[@"ext"] isEqualToString:ext]) continue;
                if (![candidate[@"name"] isEqualToString:oldName]) continue;
                [matches addObject:candidate];
            }
            if (matches.count > 1) {
                NSArray<NSString *> *oldBundles = TMContentsBundleNames(contentsDir);
                NSMutableArray<NSDictionary *> *narrowed = [NSMutableArray array];
                for (NSDictionary *candidate in matches) {
                    NSArray<NSString *> *bundles = candidate[@"bundles"];
                    if ([bundles isKindOfClass:NSArray.class] && [bundles isEqualToArray:oldBundles]) {
                        [narrowed addObject:candidate];
                    }
                }
                matches = narrowed;
            }
            if (matches.count != 1) {
                if (matches.count > 1) {
                    NSLog(@"[tendiesd] stale configuration %@ matches %lu managed descriptors; leaving untouched",
                          cfg, (unsigned long)matches.count);
                }
                continue;
            }

            NSDictionary *candidate = matches.firstObject;
            NSString *newID = candidate[@"id"];
            NSString *srcContents = candidate[@"contents"];
            if (![newID isKindOfClass:NSString.class] || ![srcContents isKindOfClass:NSString.class]) continue;
            if ([newID isEqualToString:oldID]) continue;

            NSString *versionDir = contentsDir.stringByDeletingLastPathComponent;
            NSString *newTmp = [versionDir stringByAppendingPathComponent:
                                [@"contents.tmrefresh-" stringByAppendingString:TMNewUUID()]];
            NSString *backup = [versionDir stringByAppendingPathComponent:
                                [@"contents.tmold-" stringByAppendingString:TMNewUUID()]];
            if (!TMPathInside(newTmp, versionDir) || !TMPathInside(backup, versionDir)) continue;
            NSError *copyErr = nil;
            if (![fm copyItemAtPath:srcContents toPath:newTmp error:&copyErr]) {
                [fm removeItemAtPath:newTmp error:nil];
                NSLog(@"[tendiesd] stale configuration refresh copy failed cfg=%@ error=%@",
                      cfg, TMExtractErrorMessage(copyErr));
                if (error) *error = copyErr ?: TMError(7200, @"Could not copy refreshed configuration for %@", cfg);
                return NO;
            }
            uid_t cfgUid; gid_t cfgGid;
            TMGetOwner(cfgPath, &cfgUid, &cfgGid);
            TMChownTreeBounded(newTmp, cfgUid, cfgGid, 30000);

            NSError *moveErr = nil;
            if (![fm moveItemAtPath:contentsDir toPath:backup error:&moveErr]) {
                [fm removeItemAtPath:newTmp error:nil];
                NSLog(@"[tendiesd] stale configuration refresh backup failed cfg=%@ error=%@",
                      cfg, TMExtractErrorMessage(moveErr));
                if (error) *error = moveErr ?: TMError(7201, @"Could not stage refreshed configuration for %@", cfg);
                return NO;
            }
            if (![fm moveItemAtPath:newTmp toPath:contentsDir error:&moveErr]) {
                [fm moveItemAtPath:backup toPath:contentsDir error:nil];
                [fm removeItemAtPath:newTmp error:nil];
                NSLog(@"[tendiesd] stale configuration refresh swap failed cfg=%@ error=%@",
                      cfg, TMExtractErrorMessage(moveErr));
                if (error) *error = moveErr ?: TMError(7202, @"Could not install refreshed configuration for %@", cfg);
                return NO;
            }
            if (!TMWriteDataPreservingOwnership([newID dataUsingEncoding:NSUTF8StringEncoding], markerPath)) {
                [fm removeItemAtPath:contentsDir error:nil];
                [fm moveItemAtPath:backup toPath:contentsDir error:nil];
                NSLog(@"[tendiesd] stale configuration refresh marker write failed cfg=%@", cfg);
                if (error) *error = TMError(7203, @"Could not update descriptor identifier for configuration %@", cfg);
                return NO;
            }
            [fm removeItemAtPath:backup error:nil];
            didChange = YES;
            NSLog(@"[tendiesd] refreshed stale configuration cfg=%@ ext=%@ oldID=%@ newID=%@ name=%@",
                  cfg, ext, oldID, newID, oldName);
        }
    }
    if (changed) *changed = didChange;
    return YES;
}

#pragma mark - Legacy manifest migration

/// Schema v1-v3 installs are re-keyed once (Pocket Poster rewrite) and marked
/// schema 4. Then every install is adapted to the device's logical screen
/// class (`414w-896h@2x~iphone` etc.) and marked schema 5. Schema 6 moves
/// Collections-shaped descriptors that landed in Photos into Collections.
/// Schema 7 normalizes every managed Collections descriptor (string userInfo
/// id, versions/1, classic LayeredAnimation content version, full CA index,
/// no template suggestion metadata/snapshots/supplements, Marble/Lavender
/// template conversion). Schema 8 repairs converted Marble/Lavender and
/// single-plane LayeredAnimation descriptors by synthesizing the Floating
/// plane, adding standard CA state blocks, and correcting appearance/index
/// metadata. Schema 9 adds the Collections contents
/// `com.apple.posterkit.provider.contents.galleryOptions` archive. Schema 10
/// re-runs normalization and repairs archives written from the wrong provider
/// (a valid but `$null`-named archive) with a complete stock Collections
/// template carrying the managed wallpaper's display name, then refreshes
/// PosterBoard. Schema 12 relocates full-screen opaque Floating-plane
/// backdrop layers into the Background plane so PosterBoard's lock-screen
/// clock is not hidden beneath them (Checkr1n). Schema 13 applies the same
/// relocation to the per-poster configuration copies PosterBoard renders,
/// since descriptor normalization alone does not update an already-selected
/// poster. Schema 16 refreshes selected configuration copies whose descriptor
/// identifier no longer exists in the descriptor store (remove/reinstall gives
/// the pack a fresh folder and 5-digit id) by matching the configuration's
/// wallpaper name and bundle set to the single managed descriptor that fits.
/// Any failure leaves the schema at the last completed stage so the next
/// request retries.
- (void)migrateLegacyInstallsIfNeeded {
    NSInteger schema = [self manifestSchemaVersion];
    if (schema >= kCurrentManifestSchema) return;
    NSError *err = nil;
    NSString *container = [self posterBoardContainer:&err];
    if (!container) return;
    NSString *extRoot = [self extensionsRootForContainer:container];
    if (!TMIsDirectory(extRoot)) return;

    NSMutableArray *manifest = [self loadManifest];
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *groups = [NSMutableDictionary dictionary];

    for (NSDictionary *record in manifest) {
        if (![record isKindOfClass:NSDictionary.class]) continue;
        NSArray *recordEntries = [record[@"entries"] isKindOfClass:NSArray.class] ? record[@"entries"] : @[];
        for (NSDictionary *entry in recordEntries) {
            if (![entry isKindOfClass:NSDictionary.class]) continue;
            NSString *ext = entry[@"extension"];
            NSString *folder = entry[@"folder"];
            if (!TMIsSafeExtension(ext) || !TMIsSafeComponent(folder)) continue;
            NSString *descDir = [[extRoot stringByAppendingPathComponent:ext] stringByAppendingPathComponent:@"descriptors"];
            NSString *path = [descDir stringByAppendingPathComponent:folder];
            if (!TMPathInside(path, descDir) || !TMIsDirectory(path)) continue;
            NSMutableArray<NSString *> *paths = groups[folder];
            if (!paths) {
                paths = [NSMutableArray array];
                groups[folder] = paths;
            }
            if (![paths containsObject:path]) [paths addObject:path];
        }
    }

    BOOL posterBoardDirty = NO;
    if (schema < 4) {
        NSMutableSet<NSString *> *usedIDs = [self collectDescriptorIdentifiersInExtensionsRoot:extRoot];
        NSUInteger rewritten = 0;
        BOOL failed = NO;
        for (NSString *folder in [groups.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            NSArray<NSString *> *paths = groups[folder];
            NSString *oldID = paths.count ? [self numericDescriptorIDInFolder:paths.firstObject] : nil;
            if (!oldID) continue; // Symbolic descriptor identifiers are not rewritten.
            NSString *newID = [self freshDescriptorIDAvoiding:usedIDs];
            if (!newID) {
                NSLog(@"[tendiesd] migration could not find a free 5-digit identifier for %@", folder);
                failed = YES;
                continue;
            }
            [usedIDs addObject:newID];
            NSLog(@"[tendiesd] migration folder=%@ oldID=%@ newID=%@ copies=%lu", folder, oldID, newID, (unsigned long)paths.count);
            for (NSString *path in paths) {
                if ([self rewriteIdentifiersInFolder:path newID:newID]) {
                    rewritten++;
                } else {
                    NSLog(@"[tendiesd] migration rewrite failed for %@", path);
                    failed = YES;
                }
            }
        }
        if (failed) {
            NSLog(@"[tendiesd] legacy re-key incomplete; keeping manifest schema at %ld for retry",
                  (long)[self manifestSchemaVersion]);
            return;
        }
        if (![self saveManifest:manifest version:4]) {
            NSLog(@"[tendiesd] migration could not save schema 4 manifest");
            return;
        }
        posterBoardDirty = rewritten > 0;
        schema = 4;
    }

    if (schema < 4) return;

    NSString *screenClass = [self resolvedScreenClassForRequest:@{} updateCache:NO];
    NSString *deviceModel = [self resolvedDeviceModelForRequest:@{} updateCache:NO];
    if (!TMIsValidScreenClass(screenClass)) {
        NSLog(@"[tendiesd] screen-class migration waiting: device class unknown (model=%@)", deviceModel ?: @"?");
        if (posterBoardDirty) [self reloadPosterBoardForContainer:container];
        return;
    }

    NSUInteger adapted = 0;
    BOOL failed = NO;
    for (NSString *folder in [groups.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        for (NSString *path in groups[folder]) {
            BOOL changed = NO;
            NSError *adaptErr = nil;
            if ([self adaptScreenClassInFolder:path
                                   targetClass:screenClass
                                   deviceModel:deviceModel
                                    oldClasses:nil
                                       changed:&changed
                                         error:&adaptErr]) {
                if (changed) adapted++;
            } else {
                NSLog(@"[tendiesd] screen-class migration failed for %@: %@", path, TMExtractErrorMessage(adaptErr));
                failed = YES;
            }
        }
    }
    if (failed) {
        NSLog(@"[tendiesd] screen-class migration incomplete; keeping manifest schema at 4 for retry");
        if (posterBoardDirty) [self reloadPosterBoardForContainer:container];
        return;
    }

    NSUInteger retargeted = 0;
    BOOL retargetFailed = NO;
    if (schema < 6) {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *photosDesc = [[extRoot stringByAppendingPathComponent:kExtPhotos] stringByAppendingPathComponent:@"descriptors"];
        NSString *collectionsDesc = [[extRoot stringByAppendingPathComponent:kExtCollections] stringByAppendingPathComponent:@"descriptors"];
        for (NSUInteger i = 0; i < manifest.count; i++) {
            if (![manifest[i] isKindOfClass:NSDictionary.class]) continue;
            NSMutableDictionary *record = [manifest[i] mutableCopy];
            NSArray *entries = [record[@"entries"] isKindOfClass:NSArray.class] ? record[@"entries"] : @[];
            NSMutableArray *newEntries = [NSMutableArray arrayWithCapacity:entries.count];
            BOOL changed = NO;
            for (id entryObj in entries) {
                if (![entryObj isKindOfClass:NSDictionary.class]) {
                    [newEntries addObject:entryObj];
                    continue;
                }
                NSMutableDictionary *entry = [entryObj mutableCopy];
                NSString *ext = entry[@"extension"];
                NSString *folder = entry[@"folder"];
                if ([ext isEqualToString:kExtPhotos] && TMIsSafeComponent(folder)) {
                    NSString *src = [photosDesc stringByAppendingPathComponent:folder];
                    NSString *dst = [collectionsDesc stringByAppendingPathComponent:folder];
                    if (TMPathInside(src, photosDesc) && TMIsDirectory(src) && TMFolderLooksLikeCollectionsDescriptor(src)) {
                        NSError *moveErr = nil;
                        BOOL moved = NO;
                        if (TMPathInside(dst, collectionsDesc)) {
                            if ([fm fileExistsAtPath:dst]) {
                                [fm removeItemAtPath:src error:nil];
                                moved = YES;
                            } else {
                                uid_t uid; gid_t gid;
                                TMGetOwner(src, &uid, &gid);
                                if ([fm createDirectoryAtPath:collectionsDesc withIntermediateDirectories:YES attributes:nil error:nil]) {
                                    chown(collectionsDesc.fileSystemRepresentation, uid, gid);
                                    chmod(collectionsDesc.fileSystemRepresentation, 0755);
                                    if ([fm moveItemAtPath:src toPath:dst error:&moveErr]) {
                                        moved = YES;
                                    } else {
                                        NSLog(@"[tendiesd] retarget move failed folder=%@: %@", folder, moveErr.localizedDescription ?: @"unknown");
                                    }
                                }
                            }
                        }
                        if (moved) {
                            entry[@"extension"] = kExtCollections;
                            changed = YES;
                            retargeted++;
                            NSLog(@"[tendiesd] retargeted descriptor folder=%@ from=Photos to=Collections", folder);
                        } else {
                            retargetFailed = YES;
                        }
                    }
                }
                [newEntries addObject:entry];
            }
            if (changed) {
                record[@"entries"] = newEntries;
                NSString *firstExt = [newEntries.firstObject isKindOfClass:NSDictionary.class] ? newEntries.firstObject[@"extension"] : nil;
                if ([firstExt isKindOfClass:NSString.class]) record[@"target"] = firstExt;
                manifest[i] = record;
                posterBoardDirty = YES;
            }
        }
        if (retargetFailed) {
            NSLog(@"[tendiesd] Photos-to-Collections retarget incomplete; keeping manifest schema at %ld for retry",
                  (long)[self manifestSchemaVersion]);
            if (posterBoardDirty) [self reloadPosterBoardForContainer:container];
            return;
        }
    }

    NSMutableArray *updatedManifest = [NSMutableArray arrayWithCapacity:manifest.count];
    for (id obj in manifest) {
        if (![obj isKindOfClass:NSDictionary.class]) {
            [updatedManifest addObject:obj];
            continue;
        }
        NSMutableDictionary *record = [obj mutableCopy];
        record[@"screenClass"] = screenClass;
        if (deviceModel.length) record[@"deviceModel"] = deviceModel;
        [updatedManifest addObject:record];
    }
    NSUInteger normalized = 0;
    BOOL normalizeFailed = NO;
    NSSet<NSString *> *managedPaths = [self managedDescriptorPathsFromRecords:updatedManifest
                                                                extensionsRoot:extRoot];
    if (schema < kCurrentManifestSchema) {
        for (NSUInteger i = 0; i < updatedManifest.count; i++) {
            id obj = updatedManifest[i];
            if (![obj isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *record = obj;
            NSArray *entries = [record[@"entries"] isKindOfClass:NSArray.class] ? record[@"entries"] : @[];
            NSString *recordName = [record[@"name"] isKindOfClass:NSString.class] ? record[@"name"] : nil;
            for (id entryObj in entries) {
                if (![entryObj isKindOfClass:NSDictionary.class]) continue;
                NSDictionary *entry = entryObj;
                NSString *ext = entry[@"extension"];
                NSString *folder = entry[@"folder"];
                if (![ext isKindOfClass:NSString.class] || ![folder isKindOfClass:NSString.class]) continue;
                if (![ext isEqualToString:kExtCollections] && ![ext isEqualToString:kExtCollectionsModern]) continue;
                if (!TMIsSafeExtension(ext) || !TMIsSafeComponent(folder)) continue;
                NSString *path = [[[extRoot stringByAppendingPathComponent:ext]
                                   stringByAppendingPathComponent:@"descriptors"]
                                  stringByAppendingPathComponent:folder];
                if (!TMPathInside(path, [[extRoot stringByAppendingPathComponent:ext]
                                          stringByAppendingPathComponent:@"descriptors"])) continue;
                if (!TMIsDirectory(path)) continue;
                BOOL didChange = NO;
                NSError *normErr = nil;
                if (![self normalizeCollectionsDescriptorAtPath:path
                                                     displayName:recordName ?: @"Wallpaper"
                                             fallbackScreenClass:screenClass
                                                       skipPaths:managedPaths
                                                  extensionsRoot:extRoot
                                                         changed:&didChange
                                                           error:&normErr]) {
                    NSLog(@"[tendiesd] Collections normalization failed ext=%@ folder=%@ error=%@",
                          ext, folder, TMExtractErrorMessage(normErr));
                    normalizeFailed = YES;
                    continue;
                }
                if (didChange) {
                    normalized++;
                    posterBoardDirty = YES;
                    NSLog(@"[tendiesd] normalized Collections descriptor ext=%@ folder=%@ name=%@",
                          ext, folder, recordName ?: @"?");
                }
            }
        }
        if (normalizeFailed) {
            NSInteger retrySchema = MAX(schema, (NSInteger)7);
            if (![self saveManifest:updatedManifest version:retrySchema]) {
                NSLog(@"[tendiesd] could not save intermediate schema %ld manifest", (long)retrySchema);
            }
            NSLog(@"[tendiesd] Collections normalization incomplete; keeping manifest schema at %ld for retry (normalized=%lu)",
                  (long)retrySchema, (unsigned long)normalized);
            if (posterBoardDirty) [self reloadPosterBoardForContainer:container];
            return;
        }
    }
    if (schema < kCurrentManifestSchema) {
        BOOL configChanged = NO;
        NSError *configErr = nil;
        if (![self relocateOpaqueFloatingBackdropsInConfigurationsForRecords:updatedManifest
                                                               extensionsRoot:extRoot
                                                                      changed:&configChanged
                                                                        error:&configErr]) {
            NSLog(@"[tendiesd] configuration backdrop relocation failed: %@", TMExtractErrorMessage(configErr));
            NSInteger retrySchema = MAX(schema, (NSInteger)13);
            if (![self saveManifest:updatedManifest version:retrySchema]) {
                NSLog(@"[tendiesd] could not save intermediate schema %ld manifest", (long)retrySchema);
            }
            if (posterBoardDirty) [self reloadPosterBoardForContainer:container];
            return;
        }
        if (configChanged) {
            posterBoardDirty = YES;
            NSLog(@"[tendiesd] relocated Floating backdrops in active configuration copies");
        }
    }
    if (schema < kCurrentManifestSchema) {
        BOOL staleChanged = NO;
        NSError *staleErr = nil;
        if (![self refreshStaleConfigurationsForRecords:updatedManifest
                                         extensionsRoot:extRoot
                                                changed:&staleChanged
                                                  error:&staleErr]) {
            NSLog(@"[tendiesd] stale configuration refresh failed: %@", TMExtractErrorMessage(staleErr));
            NSInteger retrySchema = MAX(schema, (NSInteger)15);
            if (![self saveManifest:updatedManifest version:retrySchema]) {
                NSLog(@"[tendiesd] could not save intermediate schema %ld manifest", (long)retrySchema);
            }
            if (posterBoardDirty) [self reloadPosterBoardForContainer:container];
            return;
        }
        if (staleChanged) {
            posterBoardDirty = YES;
            NSLog(@"[tendiesd] refreshed stale active configuration copies");
        }
    }
    if (![self saveManifest:updatedManifest version:kCurrentManifestSchema]) {
        NSLog(@"[tendiesd] migration could not save schema %ld manifest", (long)kCurrentManifestSchema);
        if (posterBoardDirty) [self reloadPosterBoardForContainer:container];
        return;
    }
    NSLog(@"[tendiesd] migration complete schema=%ld target=%@ model=%@ adapted=%lu retargeted=%lu normalized=%lu",
          (long)kCurrentManifestSchema, screenClass, deviceModel ?: @"?", (unsigned long)adapted, (unsigned long)retargeted, (unsigned long)normalized);
    if (posterBoardDirty || adapted > 0 || retargeted > 0 || normalized > 0) {
        [self reloadPosterBoardForContainer:container];
    }
}

#pragma mark - Tree copy

- (BOOL)copyTree:(NSString *)source to:(NSString *)destination uid:(uid_t)uid gid:(gid_t)gid error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *parent = destination.stringByDeletingLastPathComponent;
    if (![fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:error]) {
        return NO;
    }
    if (![fm copyItemAtPath:source toPath:destination error:error]) {
        return NO;
    }
    chmod(destination.fileSystemRepresentation, 0755);
    chown(destination.fileSystemRepresentation, uid, gid);

    NSDirectoryEnumerator<NSString *> *enumerator = [fm enumeratorAtPath:destination];
    for (NSString *rel in enumerator) {
        NSString *full = [destination stringByAppendingPathComponent:rel];
        struct stat st;
        if (lstat(full.fileSystemRepresentation, &st) != 0) continue;
        if (S_ISLNK(st.st_mode)) {
            [fm removeItemAtPath:full error:nil];
            [enumerator skipDescendants];
            continue;
        }
        if (S_ISDIR(st.st_mode)) {
            chmod(full.fileSystemRepresentation, 0755);
            chown(full.fileSystemRepresentation, uid, gid);
        } else if (S_ISREG(st.st_mode)) {
            mode_t mode = (st.st_mode & 0111) ? 0755 : 0644;
            chmod(full.fileSystemRepresentation, mode);
            chown(full.fileSystemRepresentation, uid, gid);
        }
    }
    return YES;
}

#pragma mark - PosterBoard preferences nudge

static NSArray<NSString *> *TMMergedStringArray(id existing, NSArray<NSString *> *additions) {
    NSMutableArray<NSString *> *merged = [NSMutableArray array];
    if ([existing isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)existing) {
            if ([item isKindOfClass:NSString.class] && ![merged containsObject:item]) {
                [merged addObject:item];
            }
        }
    }
    for (NSString *item in additions) {
        if (![merged containsObject:item]) [merged addObject:item];
    }
    return merged;
}

/// Merges PosterBoard's reload flags and extension arrays into one
/// unprotectedUserDefaults.plist, preserving every unrelated key already there.
- (BOOL)mergePosterBoardPreferencesAtPath:(NSString *)path
                             containerIDs:(NSArray<NSString *> *)containerIDs
                       completedMigrations:(NSArray<NSString *> *)completedMigrations {
    id existing = TMReadPlist(path);
    NSMutableDictionary *dict = [existing isKindOfClass:NSDictionary.class]
        ? [existing mutableCopy] : [NSMutableDictionary dictionary];
    dict[@"PBF_RESET_FILE_PROTECTIONS"] = @YES;
    dict[@"PBF_LOCALE_DID_CHANGE"] = @YES;
    dict[@"PersistedPosterContainerBundleIdentifiers"] =
        TMMergedStringArray(dict[@"PersistedPosterContainerBundleIdentifiers"], containerIDs);
    dict[@"CompletedPosterBundleIdentifierMigrations"] =
        TMMergedStringArray(dict[@"CompletedPosterBundleIdentifierMigrations"], completedMigrations);

    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    uid_t uid; gid_t gid;
    TMGetOwner(@"/var/mobile", &uid, &gid);
    BOOL wrote = TMWriteBinaryPlist(dict, path, nil);
    if (wrote) {
        chown(path.fileSystemRepresentation, uid, gid);
        chmod(path.fileSystemRepresentation, 0644);
    } else {
        NSLog(@"[tendiesd] could not write PosterBoard prefs at %@", path);
    }
    return wrote;
}

/// Writes PosterBoard's container-scoped and global unprotected defaults, then
/// SIGKILLs PosterBoard so it re-reads descriptors and the reset flags on its
/// next launch. Both stores are merged, never overwritten wholesale.
- (void)updatePosterBoardPreferencesForContainer:(NSString *)container {
    NSArray<NSString *> *containerIDs = @[
        kExtCollectionsModern, kExtCollections, kExtMercury, kExtMercuryModern, kExtPhotos
    ];
    NSArray<NSString *> *completedMigrations = @[
        @"com.apple.Posters.UnityPosterApp.ExtragalacticPoster",
        @"com.apple.Posters.WeatherPosterApp.WeatherPoster",
        @"com.apple.Posters.UnityPosterApp.Unity2025Poster",
        @"com.apple.Posters.UnityPosterApp.UnityPosterExtension",
        @"com.apple.Posters.UnityPosterApp.RhizomePoster",
        @"com.apple.Posters.KaleidoscopePosterApp.KaleidoscopePoster"
    ];
    NSArray<NSString *> *targets = @[
        [[container stringByAppendingPathComponent:@"Library/Preferences"]
            stringByAppendingPathComponent:@"com.apple.PosterBoard.unprotectedUserDefaults.plist"],
        @"/var/mobile/Library/Preferences/com.apple.PosterBoard.unprotectedUserDefaults.plist"
    ];
    for (NSString *path in targets) {
        [self mergePosterBoardPreferencesAtPath:path
                                   containerIDs:containerIDs
                             completedMigrations:completedMigrations];
    }
}

- (NSUInteger)clearGalleryCacheInContainer:(NSString *)container {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *store = [container stringByAppendingPathComponent:@"Library/Application Support/PRBPosterExtensionDataStore"];
    if (!TMIsDirectory(store)) return 0;
    NSMutableArray<NSString *> *caches = [NSMutableArray array];
    NSString *rootCache = [store stringByAppendingPathComponent:@"GalleryCache"];
    if (TMIsDirectory(rootCache)) [caches addObject:rootCache];
    for (NSString *name in TMNumericSubdirectories(store)) {
        NSString *cache = [[store stringByAppendingPathComponent:name] stringByAppendingPathComponent:@"GalleryCache"];
        if (TMIsDirectory(cache)) [caches addObject:cache];
    }
    NSUInteger removed = 0;
    for (NSString *cache in caches) {
        NSArray<NSString *> *children = [fm contentsOfDirectoryAtPath:cache error:nil] ?: @[];
        for (NSString *child in children) {
            if ([fm removeItemAtPath:[cache stringByAppendingPathComponent:child] error:nil]) removed++;
        }
    }
    return removed;
}

- (int)reloadPosterBoardForContainer:(NSString *)container {
    [self updatePosterBoardPreferencesForContainer:container];
    int killed = TMKillProcessesNamed(@"PosterBoard");
    NSUInteger cleared = [self clearGalleryCacheInContainer:container];
    // The live lock screen is rendered by the CollectionsPoster extension
    // process already holding the old configuration in memory; killing
    // PosterBoard alone leaves it stale until a manual respring.
    int collectionsKilled = TMKillProcessesNamed(@"CollectionsPoster");
    NSLog(@"[tendiesd] PosterBoard prefs refreshed; killed %d PosterBoard and %d CollectionsPoster process(es); cleared %lu GalleryCache item(s)",
          killed, collectionsKilled, (unsigned long)cleared);
    return killed;
}

static NSString *TMShortList(NSArray<NSString *> *items, NSUInteger limit, NSUInteger maxChars);

static NSString *TMQuoteSQLIdentifier(NSString *name) {
    return [NSString stringWithFormat:@"\"%@\"", [name stringByReplacingOccurrencesOfString:@"\"" withString:@"\"\""]];
}

static NSString *TMSQLiteCellText(sqlite3_stmt *stmt, int col) {
    switch (sqlite3_column_type(stmt, col)) {
        case SQLITE_NULL:
            return @"NULL";
        case SQLITE_INTEGER:
            return [NSString stringWithFormat:@"%lld", sqlite3_column_int64(stmt, col)];
        case SQLITE_FLOAT:
            return [NSString stringWithFormat:@"%g", sqlite3_column_double(stmt, col)];
        case SQLITE_BLOB:
            return [NSString stringWithFormat:@"[blob %d bytes]", sqlite3_column_bytes(stmt, col)];
        case SQLITE_TEXT: {
            const unsigned char *bytes = sqlite3_column_text(stmt, col);
            int len = sqlite3_column_bytes(stmt, col);
            if (!bytes || len <= 0) return @"";
            NSString *value = [[NSString alloc] initWithBytes:bytes length:(NSUInteger)len encoding:NSUTF8StringEncoding];
            return value ?: @"(invalid utf8)";
        }
    }
    return @"?";
}

static NSString *TMSQLiteQueryText(sqlite3 *db, NSString *sql, NSUInteger maxRows) {
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &stmt, NULL) != SQLITE_OK || !stmt) {
        NSString *message = [NSString stringWithFormat:@"(query error: %s)", sqlite3_errmsg(db)];
        if (stmt) sqlite3_finalize(stmt);
        return message;
    }
    int cols = sqlite3_column_count(stmt);
    NSMutableArray<NSString *> *header = [NSMutableArray array];
    for (int c = 0; c < cols; c++) {
        const char *name = sqlite3_column_name(stmt, c);
        [header addObject:name ? [NSString stringWithUTF8String:name] : @"?"];
    }
    NSMutableString *out = [NSMutableString stringWithString:[header componentsJoinedByString:@" | "]];
    NSUInteger rows = 0;
    BOOL more = NO;
    int rc = SQLITE_OK;
    while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
        if (rows >= maxRows) { more = YES; break; }
        NSMutableArray<NSString *> *cells = [NSMutableArray arrayWithCapacity:(NSUInteger)cols];
        for (int c = 0; c < cols; c++) [cells addObject:TMSQLiteCellText(stmt, c)];
        [out appendFormat:@"\n%@", [cells componentsJoinedByString:@" | "]];
        rows++;
    }
    if (rc != SQLITE_DONE && rc != SQLITE_ROW) {
        [out appendFormat:@"\n(step error: %s)", sqlite3_errmsg(db)];
    }
    if (more) [out appendFormat:@"\n(+ more rows)"];
    sqlite3_finalize(stmt);
    return out;
}

static NSDictionary *TMSQLiteSnapshot(NSString *dbPath) {
    if (dbPath.length == 0) {
        return @{ @"ok": @NO, @"exists": @NO, @"path": @"(not found)", @"text": @"(PosterBoard database not found)" };
    }
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:dbPath error:nil];
    if (!attrs || ![attrs[NSFileType] isEqualToString:NSFileTypeRegular]) {
        return @{ @"ok": @NO, @"exists": @NO, @"path": dbPath, @"text": @"(PosterBoard database not found)" };
    }
    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(dbPath.fileSystemRepresentation, &db,
                             SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, NULL);
    if (rc != SQLITE_OK || !db) {
        NSString *message = db ? [NSString stringWithUTF8String:sqlite3_errmsg(db)] : @"open failed";
        if (db) sqlite3_close(db);
        NSString *text = [NSString stringWithFormat:@"(sqlite open failed: %@)", message ?: @"?"];
        return @{ @"ok": @NO, @"exists": @YES, @"path": dbPath, @"text": text, @"error": message ?: @"open failed" };
    }
    sqlite3_busy_timeout(db, 1500);
    NSMutableString *text = [NSMutableString string];
    [text appendFormat:@"path=%@\nbytes=%llu\n", dbPath, [attrs[NSFileSize] unsignedLongLongValue]];
    for (NSString *suffix in @[ @"-wal", @"-shm" ]) {
        NSString *side = [dbPath stringByAppendingString:suffix];
        NSDictionary *sideAttrs = [NSFileManager.defaultManager attributesOfItemAtPath:side error:nil];
        [text appendFormat:@"%@=%@\n", suffix, sideAttrs ? [NSString stringWithFormat:@"%llu bytes", [sideAttrs[NSFileSize] unsignedLongLongValue]] : @"missing"];
    }

    NSMutableArray<NSString *> *tables = [NSMutableArray array];
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name", -1, &stmt, NULL) == SQLITE_OK) {
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            const unsigned char *name = sqlite3_column_text(stmt, 0);
            if (name && tables.count < 48) [tables addObject:[NSString stringWithUTF8String:(const char *)name] ?: @"?"];
        }
    }
    if (stmt) sqlite3_finalize(stmt);

    NSInteger posterCount = -1;
    for (NSString *table in tables) {
        NSString *countSql = [NSString stringWithFormat:@"SELECT COUNT(*) FROM %@", TMQuoteSQLIdentifier(table)];
        sqlite3_stmt *countStmt = NULL;
        NSInteger count = -1;
        if (sqlite3_prepare_v2(db, countSql.UTF8String, -1, &countStmt, NULL) == SQLITE_OK) {
            if (sqlite3_step(countStmt) == SQLITE_ROW) count = (NSInteger)sqlite3_column_int64(countStmt, 0);
        }
        if (countStmt) sqlite3_finalize(countStmt);
        [text appendFormat:@"table %@: rows=%@\n", table, count >= 0 ? [NSString stringWithFormat:@"%ld", (long)count] : @"(error)"];
        if ([table isEqualToString:@"poster"]) posterCount = count;
        NSString *sampleSQL = nil;
        if ([table isEqualToString:@"poster"]) {
            sampleSQL = @"SELECT posterId, UUID, providerId FROM poster ORDER BY posterId LIMIT 48";
        } else if ([table isEqualToString:@"posterAttributes"]) {
            sampleSQL = @"SELECT posterUUID, roleId, attributeIdentifier, length(attributePayload) FROM posterAttributes ORDER BY rowid LIMIT 64";
        } else if ([table isEqualToString:@"posterRoleMembership"]) {
            sampleSQL = @"SELECT posterUUID, roleId, roleSortKey FROM posterRoleMembership ORDER BY rowid LIMIT 64";
        }
        if (sampleSQL) {
            NSString *sample = TMSQLiteQueryText(db, sampleSQL, 64);
            for (NSString *line in [sample componentsSeparatedByString:@"\n"]) {
                [text appendFormat:@"  %@\n", line];
            }
        }
    }
    if (tables.count == 0) [text appendString:@"tables: (none)\n"];
    [text appendFormat:@"posterRows=%ld\n", (long)posterCount];
    sqlite3_close(db);
    return @{
        @"ok": @YES,
        @"exists": @YES,
        @"path": dbPath,
        @"bytes": attrs[NSFileSize] ?: @0,
        @"tableCount": @(tables.count),
        @"posterRows": @(posterCount),
        @"text": text
    };
}

#pragma mark - Status

- (NSDictionary *)opStatus {
    NSError *err = nil;
    NSString *pb = [self posterBoardContainer:&err];
    NSMutableDictionary *resp = [@{
        @"ok": @YES,
        @"version": TMDaemonVersion,
        @"pbFound": @(pb != nil),
        @"pbContainer": pb ?: [NSNull null]
    } mutableCopy];
    if (!pb && err) resp[@"pbError"] = TMExtractErrorMessage(err);
    return resp;
}

static NSDictionary *TMPreferenceSummary(NSString *path) {
    id obj = TMReadPlist(path);
    NSDictionary *dict = [obj isKindOfClass:NSDictionary.class] ? obj : nil;
    return @{
        @"exists": @(dict != nil),
        @"resetProtections": @(dict[@"PBF_RESET_FILE_PROTECTIONS"] != nil ? [dict[@"PBF_RESET_FILE_PROTECTIONS"] boolValue] : NO),
        @"localeDidChange": @(dict[@"PBF_LOCALE_DID_CHANGE"] != nil ? [dict[@"PBF_LOCALE_DID_CHANGE"] boolValue] : NO)
    };
}

- (NSString *)posterBoardDatabasePathInContainer:(NSString *)container {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = [container stringByAppendingPathComponent:@"Library/Application Support/PRBPosterExtensionDataStore"];
    if (!TMIsDirectory(root)) return nil;
    NSString *dbName = @"PBFPosterExtensionDataStoreSQLiteDatabase.sqlite3";
    NSString *direct = [root stringByAppendingPathComponent:dbName];
    if ([fm fileExistsAtPath:direct]) return direct;
    NSArray<NSString *> *subdirs = [[fm contentsOfDirectoryAtPath:root error:nil]
                                    sortedArrayUsingSelector:@selector(compare:)] ?: @[];
    for (NSString *name in subdirs) {
        if ([name hasPrefix:@"."] || !TMIsSafeComponent(name)) continue;
        NSString *candidate = [[root stringByAppendingPathComponent:name] stringByAppendingPathComponent:dbName];
        if ([fm fileExistsAtPath:candidate]) return candidate;
    }
    return nil;
}

- (NSDictionary *)galleryCacheSnapshotForContainer:(NSString *)container {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *store = [container stringByAppendingPathComponent:@"Library/Application Support/PRBPosterExtensionDataStore"];
    NSMutableArray<NSString *> *cachePaths = [NSMutableArray array];
    if (TMIsDirectory(store)) {
        NSString *rootCache = [store stringByAppendingPathComponent:@"GalleryCache"];
        if (TMIsDirectory(rootCache)) [cachePaths addObject:rootCache];
        for (NSString *name in TMNumericSubdirectories(store)) {
            NSString *cache = [[store stringByAppendingPathComponent:name] stringByAppendingPathComponent:@"GalleryCache"];
            if (TMIsDirectory(cache)) [cachePaths addObject:cache];
        }
    }
    NSMutableArray<NSDictionary *> *caches = [NSMutableArray array];
    NSMutableString *text = [NSMutableString string];
    NSUInteger totalEntries = 0;
    for (NSString *cache in cachePaths) {
        NSArray<NSString *> *children = [[fm contentsOfDirectoryAtPath:cache error:nil]
                                         sortedArrayUsingSelector:@selector(compare:)] ?: @[];
        totalEntries += children.count;
        NSUInteger shown = MIN(children.count, (NSUInteger)64);
        NSArray<NSString *> *names = shown ? [children subarrayWithRange:NSMakeRange(0, shown)] : @[];
        NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
        [text appendFormat:@"%@: entries=%lu names=[%@]\n", cache, (unsigned long)children.count,
         TMShortList(names, 64, 1600)];
        NSUInteger detailShown = MIN(children.count, (NSUInteger)12);
        for (NSUInteger i = 0; i < detailShown; i++) {
            NSString *child = children[i];
            if ([child hasPrefix:@"."]) continue;
            NSString *full = [cache stringByAppendingPathComponent:child];
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
            unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
            BOOL isFile = [attrs[NSFileType] isEqualToString:NSFileTypeRegular];
            NSString *summary = @"(not a regular file)";
            if (isFile) {
                NSData *head = nil;
                if (size > 0 && size <= 512 * 1024) {
                    head = [NSData dataWithContentsOfFile:full options:NSDataReadingMappedIfSafe error:nil];
                } else if (size > 512 * 1024) {
                    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:full];
                    if (fh) {
                        @try { head = [fh readDataOfLength:4096]; } @catch (NSException *e) { head = nil; } @finally { [fh closeFile]; }
                        summary = [NSString stringWithFormat:@"oversized size=%llu headBytes=%lu", size, (unsigned long)head.length];
                    }
                }
                if (head.length) {
                    id plist = [NSPropertyListSerialization propertyListWithData:head
                                                                          options:NSPropertyListImmutable
                                                                           format:NULL error:nil];
                    if (plist) {
                        summary = [NSString stringWithFormat:@"plist size=%llu %@", size,
                                   TMSummarizePlistValue(plist, 0)];
                    } else if (size <= 512 * 1024) {
                        NSString *raw = [[NSString alloc] initWithData:head encoding:NSUTF8StringEncoding];
                        if (!raw) raw = [[NSString alloc] initWithData:head encoding:NSISOLatin1StringEncoding];
                        raw = [raw stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
                        if (raw.length > 240) raw = [[raw substringToIndex:240] stringByAppendingString:@"…"];
                        summary = [NSString stringWithFormat:@"raw size=%llu \"%@\"", size, raw ?: @""];
                    }
                } else if (size == 0) {
                    summary = @"empty size=0";
                }
            }
            [entries addObject:@{ @"name": child, @"bytes": @(size), @"summary": summary }];
            [text appendFormat:@"  %@: %@\n", child, summary];
        }
        if (children.count > detailShown) {
            [text appendFormat:@"  … %lu more entries not expanded\n", (unsigned long)(children.count - detailShown)];
        }
        [caches addObject:@{
            @"path": cache,
            @"entries": @(children.count),
            @"names": names,
            @"details": entries
        }];
    }
    if (cachePaths.count == 0) [text appendString:@"(no GalleryCache directories)\n"];
    return @{ @"ok": @YES, @"totalEntries": @(totalEntries), @"caches": caches, @"text": text };
}

/// Full diagnostic dump of a managed descriptor: contents markers, userInfo,
/// Wallpaper.plist fields/assets/variants, CA index and main.caml health.
- (NSDictionary *)inspectDescriptorAtPath:(NSString *)path {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *warnings = [NSMutableArray array];
    void (^warn)(NSString *) = ^(NSString *message) {
        if (message.length && ![warnings containsObject:message]) [warnings addObject:message];
    };
    NSMutableArray<NSString *> *lines = [NSMutableArray array];

    NSString *rawID = [NSString stringWithContentsOfFile:[path stringByAppendingPathComponent:kMarkerDescriptorID]
                                                encoding:NSUTF8StringEncoding error:nil];
    NSString *descID = rawID ? [rawID stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;
    [lines addObject:[NSString stringWithFormat:@"descriptor id=%@ size=%llu", descID.length ? descID : @"(missing)", TMDirectorySize(path)]];
    if (descID.length == 0) warn(@"missing descriptor identifier");
    NSArray<NSString *> *descriptorRootNames = [[fm contentsOfDirectoryAtPath:path error:nil]
                                                 sortedArrayUsingSelector:@selector(compare:)] ?: @[];
    [lines addObject:[NSString stringWithFormat:@"  descriptor root: [%@]", TMShortList(descriptorRootNames, 24, 700)]];

    NSString *targetClass = [self resolvedScreenClassForRequest:@{} updateCache:NO];
    NSString *deviceModel = [self resolvedDeviceModelForRequest:@{} updateCache:NO];
    NSString *versionsDir = [path stringByAppendingPathComponent:@"versions"];
    NSArray<NSString *> *rawVersions = [[fm contentsOfDirectoryAtPath:versionsDir error:nil]
                                        sortedArrayUsingSelector:@selector(compare:)] ?: @[];
    NSMutableArray<NSString *> *versions = [NSMutableArray array];
    for (NSString *version in rawVersions) {
        if ([version hasPrefix:@"."] || !TMIsSafeComponent(version)) continue;
        if (TMIsDirectory([versionsDir stringByAppendingPathComponent:version])) [versions addObject:version];
    }
    if (versions.count == 0) {
        warn(@"missing versions directory or version folders");
        [lines addObject:@"versions: (none)"];
    }
    for (NSString *version in versions) {
        NSString *versionDir = [versionsDir stringByAppendingPathComponent:version];
        NSString *contentsDir = [versionDir stringByAppendingPathComponent:@"contents"];
        NSArray<NSString *> *versionRootNames = [[fm contentsOfDirectoryAtPath:versionDir error:nil]
                                                 sortedArrayUsingSelector:@selector(compare:)] ?: @[];
        [lines addObject:[NSString stringWithFormat:@"version %@: contents=%@ root=[%@]",
                          version, TMIsDirectory(contentsDir) ? @"present" : @"MISSING",
                          TMShortList(versionRootNames, 24, 500)]];
        if (!TMIsDirectory(contentsDir)) {
            warn([NSString stringWithFormat:@"v%@ missing contents directory", version]);
            continue;
        }
        NSArray<NSString *> *contentsNames = [[fm contentsOfDirectoryAtPath:contentsDir error:nil]
                                              sortedArrayUsingSelector:@selector(compare:)] ?: @[];
        NSMutableArray<NSString *> *contentList = [NSMutableArray array];
        for (NSString *name in contentsNames) {
            if ([name isEqualToString:@".DS_Store"]) continue;
            [contentList addObject:name];
        }
        [lines addObject:[NSString stringWithFormat:@"  contents: [%@]", TMShortList(contentList, 24, 700)]];

        NSString *galleryPath = [contentsDir stringByAppendingPathComponent:kMarkerGalleryOptions];
        NSData *galleryData = [NSData dataWithContentsOfFile:galleryPath];
        if (!galleryData) {
            warn([NSString stringWithFormat:@"v%@ missing %@", version, kMarkerGalleryOptions]);
            [lines addObject:@"  galleryOptions: MISSING"];
        } else if (!TMIsValidGalleryOptionsData(galleryData)) {
            warn([NSString stringWithFormat:@"v%@ invalid galleryOptions archive", version]);
            [lines addObject:[NSString stringWithFormat:@"  galleryOptions: INVALID bytes=%lu", (unsigned long)galleryData.length]];
        } else {
            id gallery = [NSPropertyListSerialization propertyListWithData:galleryData
                                                                   options:NSPropertyListImmutable
                                                                    format:NULL error:nil];
            NSArray *objects = gallery[@"$objects"];
            NSDictionary *opts = TMGalleryOptionsDictionaryFromArchive(gallery);
            if (!opts) {
                warn([NSString stringWithFormat:@"v%@ galleryOptions has no ATXPosterDescriptorGalleryOptions root", version]);
            }
            id displayKey = [opts[@"displayNameLocalizationKey"] isKindOfClass:NSDictionary.class] ? opts[@"displayNameLocalizationKey"][@"CF$UID"] : nil;
            id descKey = [opts[@"descriptiveTextLocalizationKey"] isKindOfClass:NSDictionary.class] ? opts[@"descriptiveTextLocalizationKey"][@"CF$UID"] : nil;
            id spokenKey = [opts[@"spokenNameLocalizationKey"] isKindOfClass:NSDictionary.class] ? opts[@"spokenNameLocalizationKey"][@"CF$UID"] : nil;
            id displayObj = nil;
            if ([displayKey isKindOfClass:NSNumber.class]) {
                NSUInteger uid = [displayKey unsignedIntegerValue];
                if (uid < objects.count) displayObj = objects[uid];
            }
            [lines addObject:[NSString stringWithFormat:
                @"  galleryOptions: valid complete=%d bytes=%lu objects=%lu displayKey=%@ displayValue=%@ descriptiveKey=%@ spokenKey=%@ landscapeSuggest=%@ eligibleMadeForFocus=%@ shuffle=%@",
                TMIsCompleteGalleryOptionsData(galleryData) ? 1 : 0,
                (unsigned long)galleryData.length, (unsigned long)objects.count,
                TMDescribePlistValue(displayKey), TMSummarizePlistValue(displayObj, 0),
                TMDescribePlistValue(descKey),
                TMDescribePlistValue(spokenKey), TMDescribePlistValue(opts[@"allowsSystemSuggestedComplicationsInLandscape"]),
                TMDescribePlistValue(opts[@"onlyEligibleForMadeForFocusSection"]), TMDescribePlistValue(opts[@"shouldShowAsShuffleStack"])]];
            if (!TMIsCompleteGalleryOptionsData(galleryData)) {
                warn([NSString stringWithFormat:@"v%@ galleryOptions missing display name (null key)", version]);
            }
        }

        NSArray<NSString *> *sidecars = @[
            @".com.apple.posterkit.provider.contents.configurableOptions.plist",
            @".com.apple.posterkit.provider.containerURL.posterDescriptorGalleryOptions.plist"
        ];
        for (NSString *sidecar in sidecars) {
            NSString *sidecarPath = [contentsDir stringByAppendingPathComponent:sidecar];
            if (![fm fileExistsAtPath:sidecarPath]) continue;
            id scObj = TMReadPlist(sidecarPath);
            [lines addObject:[NSString stringWithFormat:@"  %@: %@", sidecar,
                              scObj ? TMSummarizePlistValue(scObj, 0) : @"INVALID/UNREADABLE"]];
        }

        NSString *userInfoPath = [contentsDir stringByAppendingPathComponent:kMarkerUserInfo];
        id uiObj = TMReadPlist(userInfoPath);
        if (![uiObj isKindOfClass:NSDictionary.class]) {
            warn([NSString stringWithFormat:@"v%@ missing or invalid userInfo", version]);
            [lines addObject:@"  userInfo: MISSING"];
        } else {
            NSDictionary *ui = uiObj;
            id uiID = ui[@"wallpaperRepresentingIdentifier"];
            id uiFile = ui[@"wallpaperRepresentingFileName"];
            [lines addObject:[NSString stringWithFormat:@"  userInfo: id=%@ file=%@ overridesBytes=%lu",
                              TMDescribePlistValue(uiID), TMDescribePlistValue(uiFile),
                              [ui[@"posterEnvironmentOverrides"] isKindOfClass:NSData.class]
                                  ? (unsigned long)[ui[@"posterEnvironmentOverrides"] length] : 0UL]];
            if (![uiID isKindOfClass:NSString.class]) {
                warn([NSString stringWithFormat:@"v%@ userInfo id is not a string", version]);
            } else if (descID.length && ![uiID isEqualToString:descID]) {
                warn([NSString stringWithFormat:@"v%@ userInfo id %@ != descriptor id %@", version, uiID, descID]);
            }
        }

        NSArray<NSString *> *bundles = TMWallpaperBundlesInContents(contentsDir);
        if (bundles.count == 0) warn([NSString stringWithFormat:@"v%@ has no .wallpaper bundle", version]);
        for (NSString *bundle in bundles) {
            NSString *bundleName = bundle.lastPathComponent;
            [lines addObject:[NSString stringWithFormat:@"  wallpaper %@", bundleName]];
            id wpObj = TMReadPlist([bundle stringByAppendingPathComponent:kMarkerWallpaper]);
            if (![wpObj isKindOfClass:NSDictionary.class]) {
                warn([NSString stringWithFormat:@"v%@/%@ missing or invalid Wallpaper.plist", version, bundleName]);
                [lines addObject:@"    Wallpaper.plist: MISSING/INVALID"];
                continue;
            }
            NSDictionary *wp = wpObj;
            [lines addObject:[NSString stringWithFormat:
                @"    fields: name=%@ version=%@ contentVersion=%@ family=%@ identifier=%@ logicalScreenClass=%@ appearanceAware=%@ preferredProminentColor=%@ productTypes=%@ wantsDeviceMotion=%@",
                TMDescribePlistValue(wp[@"name"]), TMDescribePlistValue(wp[@"version"]),
                TMDescribePlistValue(wp[@"contentVersion"]), TMDescribePlistValue(wp[@"family"]),
                TMDescribePlistValue(wp[@"identifier"]), TMDescribePlistValue(wp[@"logicalScreenClass"]),
                TMDescribePlistValue(wp[@"appearanceAware"]), TMDescribePlistValue(wp[@"preferredProminentColor"]),
                TMShortList([wp[@"productTypes"] isKindOfClass:NSArray.class] ? wp[@"productTypes"] : @[], 12, 240),
                TMDescribePlistValue(wp[@"wantsDeviceMotion"])]];
            NSString *wpClass = [wp[@"logicalScreenClass"] isKindOfClass:NSString.class] ? wp[@"logicalScreenClass"] : nil;
            if (targetClass.length && wpClass.length && ![wpClass isEqualToString:targetClass]) {
                warn([NSString stringWithFormat:@"v%@/%@ logicalScreenClass %@ != device %@", version, bundleName, wpClass, targetClass]);
            }
            NSArray *pts = [wp[@"productTypes"] isKindOfClass:NSArray.class] ? wp[@"productTypes"] : nil;
            if (deviceModel.length && pts.count && ![pts containsObject:deviceModel]) {
                warn([NSString stringWithFormat:@"v%@/%@ productTypes missing device %@", version, bundleName, deviceModel]);
            }

            id assetsObj = wp[@"assets"];
            if (![assetsObj isKindOfClass:NSDictionary.class]) {
                warn([NSString stringWithFormat:@"v%@/%@ assets missing", version, bundleName]);
            } else {
                NSDictionary *assets = assetsObj;
                for (id groupKey in [assets.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
                    id groupObj = assets[groupKey];
                    if (![groupObj isKindOfClass:NSDictionary.class]) continue;
                    NSDictionary *group = groupObj;
                    for (id variantKey in [group.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
                        id variantObj = group[variantKey];
                        if (![variantObj isKindOfClass:NSDictionary.class]) continue;
                        NSDictionary *variant = variantObj;
                        NSMutableArray<NSString *> *refs = [NSMutableArray array];
                        for (NSString *refKey in @[ @"assetFileName", @"backgroundAnimationFileName",
                                                    @"floatingAnimationFileNameKey", @"floatingAnimationFileName",
                                                    @"foregroundAnimationFileNameKey", @"foregroundAnimationFileName" ]) {
                            id refVal = variant[refKey];
                            if (![refVal isKindOfClass:NSString.class]) continue;
                            NSString *ref = refVal;
                            BOOL exists = TMIsSafeComponent(ref) &&
                                          TMIsDirectory([bundle stringByAppendingPathComponent:ref]);
                            [refs addObject:[NSString stringWithFormat:@"%@=%@(%@)", refKey, ref, exists ? @"present" : @"MISSING"]];
                            if (!exists) {
                                warn([NSString stringWithFormat:@"v%@/%@ %@/%@ %@ points to missing %@",
                                      version, bundleName, groupKey, variantKey, refKey, ref]);
                            }
                        }
                        NSString *variantType = [variant[@"type"] isKindOfClass:NSString.class] ? variant[@"type"] : nil;
                        NSString *bundleRef = [variant[@"assetFileName"] isKindOfClass:NSString.class] ? variant[@"assetFileName"] : nil;
                        if ([variantType isEqualToString:@"ParameterizedCA"] || bundleRef.length ||
                            [wp[@"family"] isEqualToString:@"Marble"] || [wp[@"family"] isEqualToString:@"Lavender"]) {
                            warn([NSString stringWithFormat:@"v%@/%@ contains unconverted template shape family=%@ type=%@ assetFileName=%@",
                                  version, bundleName, TMDescribePlistValue(wp[@"family"]),
                                  TMDescribePlistValue(variantType), TMDescribePlistValue(bundleRef)]);
                        }
                        if ([variantType isEqualToString:@"LayeredAnimation"]) {
                            id bgRef = variant[@"backgroundAnimationFileName"];
                            if (![bgRef isKindOfClass:NSString.class] || ![bgRef length]) {
                                warn([NSString stringWithFormat:@"v%@/%@ %@/%@ LayeredAnimation missing backgroundAnimationFileName",
                                      version, bundleName, groupKey, variantKey]);
                            }
                            id floatingRef = variant[@"floatingAnimationFileNameKey"] ?: variant[@"floatingAnimationFileName"];
                            if (![floatingRef isKindOfClass:NSString.class] || ![floatingRef length]) {
                                warn([NSString stringWithFormat:@"v%@/%@ %@/%@ LayeredAnimation missing floating plane reference",
                                      version, bundleName, groupKey, variantKey]);
                            }
                        }
                        [lines addObject:[NSString stringWithFormat:
                            @"    asset %@/%@: type=%@ name=%@ identifier=%@ refs=[%@]",
                            TMDescribePlistValue(groupKey), TMDescribePlistValue(variantKey),
                            TMDescribePlistValue(variantType), TMDescribePlistValue(variant[@"name"]),
                            TMDescribePlistValue(variant[@"identifier"]),
                            refs.count ? [refs componentsJoinedByString:@", "] : @"(none)"]];
                    }
                }
            }

            NSArray<NSString *> *children = [[fm contentsOfDirectoryAtPath:bundle error:nil]
                                             sortedArrayUsingSelector:@selector(compare:)] ?: @[];
            NSUInteger caCount = 0;
            for (NSString *child in children) {
                if (![child hasSuffix:@".ca"]) continue;
                NSString *caDir = [bundle stringByAppendingPathComponent:child];
                if (!TMIsDirectory(caDir)) continue;
                caCount++;
                NSString *indexPath = [caDir stringByAppendingPathComponent:@"index.xml"];
                NSString *mainPath = [caDir stringByAppendingPathComponent:@"main.caml"];
                BOOL hasIndex = [fm fileExistsAtPath:indexPath];
                BOOL hasMain = [fm fileExistsAtPath:mainPath];
                NSString *indexSummary = @"MISSING";
                if (!hasIndex) {
                    warn([NSString stringWithFormat:@"v%@/%@/%@ missing index.xml", version, bundleName, child]);
                } else {
                    id indexObj = TMReadPlist(indexPath);
                    if (![indexObj isKindOfClass:NSDictionary.class]) {
                        warn([NSString stringWithFormat:@"v%@/%@/%@ invalid index.xml", version, bundleName, child]);
                        indexSummary = @"INVALID";
                    } else {
                        NSDictionary *index = indexObj;
                        id w = index[@"documentWidth"];
                        id h = index[@"documentHeight"];
                        BOOL dims = [w isKindOfClass:NSNumber.class] && [w doubleValue] > 0 &&
                                    [h isKindOfClass:NSNumber.class] && [h doubleValue] > 0;
                        if (!dims) warn([NSString stringWithFormat:@"v%@/%@/%@ index missing document dimensions", version, bundleName, child]);
                        if (![index[@"rootDocument"] isKindOfClass:NSString.class]) {
                            warn([NSString stringWithFormat:@"v%@/%@/%@ index missing rootDocument", version, bundleName, child]);
                        }
                        if (index[@"scalesToFitInPlayer"] == nil || index[@"unitsInPixelsInPlayer"] == nil) {
                            warn([NSString stringWithFormat:@"v%@/%@/%@ index missing player scaling keys", version, bundleName, child]);
                        }
                        id manifestName = index[@"assetManifest"];
                        if ([manifestName isKindOfClass:NSString.class] && TMIsSafeComponent(manifestName) &&
                            ![fm fileExistsAtPath:[caDir stringByAppendingPathComponent:manifestName]]) {
                            warn([NSString stringWithFormat:@"v%@/%@/%@ assetManifest %@ missing on disk", version, bundleName, child, manifestName]);
                        }
                        id published = index[@"publishedObjectNames"];
                        indexSummary = [NSString stringWithFormat:
                            @"w=%@ h=%@ root=%@ manifest=%@ scales=%@ unitsPixels=%@ published=%lu",
                            TMDescribePlistValue(w), TMDescribePlistValue(h),
                            TMDescribePlistValue(index[@"rootDocument"]), TMDescribePlistValue(manifestName),
                            TMDescribePlistValue(index[@"scalesToFitInPlayer"]),
                            TMDescribePlistValue(index[@"unitsInPixelsInPlayer"]),
                            [published isKindOfClass:NSArray.class] ? (unsigned long)[published count] : 0UL];
                    }
                }
                NSString *mainSummary = @"MISSING";
                if (!hasMain) {
                    warn([NSString stringWithFormat:@"v%@/%@/%@ missing main.caml", version, bundleName, child]);
                } else {
                    NSDictionary *mainAttrs = [fm attributesOfItemAtPath:mainPath error:nil];
                    unsigned long long mainSize = [mainAttrs[NSFileSize] unsignedLongLongValue];
                    NSData *mainData = [NSData dataWithContentsOfFile:mainPath options:NSDataReadingMappedIfSafe error:nil];
                    NSString *mainText = nil;
                    if (mainData.length > 0 && mainData.length <= 32 * 1024 * 1024) {
                        mainText = [[NSString alloc] initWithData:mainData encoding:NSUTF8StringEncoding];
                    }
                    if (mainSize == 0 || (mainText.length == 0 && mainData.length > 0)) {
                        warn([NSString stringWithFormat:@"v%@/%@/%@ main.caml empty or unreadable", version, bundleName, child]);
                    }
                    if (mainText.length) {
                        BOOL hasStates = [mainText rangeOfString:@"<states"].location != NSNotFound;
                        BOOL hasTransitions = [mainText rangeOfString:@"<stateTransitions"].location != NSNotFound;
                        BOOL hasLayer = [mainText rangeOfString:@"<CALayer"].location != NSNotFound;
                        if (!hasStates) warn([NSString stringWithFormat:@"v%@/%@/%@ main.caml missing <states>", version, bundleName, child]);
                        if (!hasTransitions) warn([NSString stringWithFormat:@"v%@/%@/%@ main.caml missing <stateTransitions>", version, bundleName, child]);
                        if (!hasLayer) warn([NSString stringWithFormat:@"v%@/%@/%@ main.caml missing CALayer", version, bundleName, child]);
                        mainSummary = [NSString stringWithFormat:@"bytes=%llu states=%d transitions=%d layers=%d",
                                       mainSize, hasStates, hasTransitions, hasLayer];
                    } else {
                        mainSummary = [NSString stringWithFormat:@"bytes=%llu unreadable", mainSize];
                    }
                }
                [lines addObject:[NSString stringWithFormat:@"    ca %@: index[%@] main[%@]", child, indexSummary, mainSummary]];
            }
            if (caCount == 0) warn([NSString stringWithFormat:@"v%@/%@ has no .ca plane directory", version, bundleName]);
        }
    }
    return @{ @"warnings": warnings, @"text": [lines componentsJoinedByString:@"\n"] };
}

- (NSDictionary *)opDiagnostics {
    NSError *err = nil;
    NSString *container = [self posterBoardContainer:&err];
    NSString *deviceModel = [self resolvedDeviceModelForRequest:@{} updateCache:NO];
    NSString *screenClass = [self resolvedScreenClassForRequest:@{} updateCache:NO];
    NSMutableDictionary *resp = [@{
        @"ok": @YES,
        @"version": TMDaemonVersion,
        @"manifestSchema": @([self manifestSchemaVersion]),
        @"deviceModel": deviceModel ?: @"?",
        @"screenClass": screenClass ?: @"?",
        @"pbFound": @(container != nil),
        @"pbContainer": container ?: [NSNull null]
    } mutableCopy];
    if (!container && err) resp[@"pbError"] = TMExtractErrorMessage(err);

    NSMutableArray *manifest = [self loadManifest];
    NSUInteger manifestEntries = 0;
    NSUInteger liveManagedEntries = 0;
    NSMutableArray<NSString *> *healthWarnings = [NSMutableArray array];
    void (^addWarning)(NSString *) = ^(NSString *message) {
        if (message.length && ![healthWarnings containsObject:message] && healthWarnings.count < 400) {
            [healthWarnings addObject:message];
        }
    };
    NSInteger schema = [self manifestSchemaVersion];
    if (schema < kCurrentManifestSchema) {
        addWarning([NSString stringWithFormat:@"manifest schema is %ld (expected %ld); migration incomplete",
                    (long)schema, (long)kCurrentManifestSchema]);
    }
    if (!container) {
        addWarning([@"PosterBoard container not found" stringByAppendingString:
                    err ? [@": " stringByAppendingString:TMExtractErrorMessage(err)] : @""]);
    }
    NSString *extRoot = container ? [self extensionsRootForContainer:container] : nil;
    if (container) {
        resp[@"extensionsRoot"] = extRoot;
        BOOL extRootExists = TMIsDirectory(extRoot);
        resp[@"extensionsRootExists"] = @(extRootExists);
        if (!extRootExists) addWarning(@"PosterBoard extensions directory is missing");

        NSFileManager *fm = NSFileManager.defaultManager;
        NSMutableArray<NSDictionary *> *extensionSummaries = [NSMutableArray array];
        NSArray<NSString *> *extensions = TMIsDirectory(extRoot)
            ? [fm contentsOfDirectoryAtPath:extRoot error:nil] : @[];
        for (NSString *ext in [extensions sortedArrayUsingSelector:@selector(compare:)]) {
            if (!TMIsSafeExtension(ext)) continue;
            NSString *descDir = [[extRoot stringByAppendingPathComponent:ext]
                                 stringByAppendingPathComponent:@"descriptors"];
            if (!TMIsDirectory(descDir)) continue;
            NSArray<NSString *> *folders = [fm contentsOfDirectoryAtPath:descDir error:nil];
            NSMutableArray<NSString *> *componentFolders = [NSMutableArray array];
            NSMutableArray<NSString *> *numericIDs = [NSMutableArray array];
            for (NSString *folder in [folders sortedArrayUsingSelector:@selector(compare:)]) {
                if ([folder hasPrefix:@"."] || !TMIsSafeComponent(folder)) continue;
                NSString *path = [descDir stringByAppendingPathComponent:folder];
                if (!TMIsDirectory(path)) continue;
                [componentFolders addObject:folder];
                NSString *marker = [path stringByAppendingPathComponent:kMarkerDescriptorID];
                NSString *raw = [NSString stringWithContentsOfFile:marker encoding:NSUTF8StringEncoding error:nil];
                NSString *token = raw ? TMNumericToken(raw) : nil;
                if (token) [numericIDs addObject:token];
            }
            [numericIDs sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
                return [a compare:b options:NSNumericSearch];
            }];
            NSUInteger idLimit = MIN(numericIDs.count, (NSUInteger)64);
            NSUInteger folderLimit = MIN(componentFolders.count, (NSUInteger)24);
            [extensionSummaries addObject:@{
                @"extension": ext,
                @"descriptorCount": @(componentFolders.count),
                @"numericIDs": [numericIDs subarrayWithRange:NSMakeRange(0, idLimit)],
                @"folders": [componentFolders subarrayWithRange:NSMakeRange(0, folderLimit)]
            }];
        }
        resp[@"extensions"] = extensionSummaries;

        for (NSDictionary *record in manifest) {
            if (![record isKindOfClass:NSDictionary.class]) continue;
            NSArray *recordEntries = [record[@"entries"] isKindOfClass:NSArray.class] ? record[@"entries"] : @[];
            for (NSDictionary *entry in recordEntries) {
                if (![entry isKindOfClass:NSDictionary.class]) continue;
                NSString *ext = entry[@"extension"];
                NSString *folder = entry[@"folder"];
                if (!TMIsSafeExtension(ext) || !TMIsSafeComponent(folder)) continue;
                manifestEntries++;
                NSString *path = [[[extRoot stringByAppendingPathComponent:ext]
                                   stringByAppendingPathComponent:@"descriptors"]
                                  stringByAppendingPathComponent:folder];
                if (TMIsDirectory(path)) {
                    liveManagedEntries++;
                    NSDictionary *inspection = [self inspectDescriptorAtPath:path];
                    NSArray<NSString *> *descriptorWarnings = [inspection[@"warnings"] isKindOfClass:NSArray.class]
                        ? inspection[@"warnings"] : @[];
                    for (NSString *warning in descriptorWarnings) {
                        addWarning([NSString stringWithFormat:@"%@/%@: %@", ext, folder, warning]);
                    }
                } else {
                    addWarning([NSString stringWithFormat:@"managed entry %@/%@ missing on disk", ext, folder]);
                }
            }
        }
        resp[@"prefsContainer"] = TMPreferenceSummary(
            [[container stringByAppendingPathComponent:@"Library/Preferences"]
             stringByAppendingPathComponent:@"com.apple.PosterBoard.unprotectedUserDefaults.plist"]);

        NSString *dbPath = [self posterBoardDatabasePathInContainer:container];
        NSDictionary *sqlite = TMSQLiteSnapshot(dbPath);
        resp[@"sqlite"] = sqlite;
        if (![sqlite[@"ok"] boolValue]) {
            addWarning(sqlite[@"text"] ?: @"PosterBoard SQLite database unavailable");
        } else if ([sqlite[@"posterRows"] integerValue] < 0) {
            addWarning(@"PosterBoard SQLite poster table could not be queried");
        } else if ([sqlite[@"posterRows"] integerValue] == 0) {
            addWarning(@"PosterBoard SQLite database has 0 poster rows");
        }
        NSDictionary *galleryCache = [self galleryCacheSnapshotForContainer:container];
        resp[@"galleryCache"] = galleryCache;
        if ([galleryCache[@"totalEntries"] unsignedIntegerValue] > 0) {
            addWarning([NSString stringWithFormat:@"GalleryCache still has %@ entries",
                        galleryCache[@"totalEntries"]]);
        }
    }
    resp[@"prefsGlobal"] = TMPreferenceSummary(
        @"/var/mobile/Library/Preferences/com.apple.PosterBoard.unprotectedUserDefaults.plist");
    resp[@"manifestPacks"] = @(manifest.count);
    resp[@"manifestEntries"] = @(manifestEntries);
    resp[@"liveManagedEntries"] = @(liveManagedEntries);
    resp[@"missingManagedEntries"] = @(manifestEntries - MIN(manifestEntries, liveManagedEntries));
    resp[@"healthWarnings"] = healthWarnings;
    return resp;
}

#pragma mark - Log bundle

static NSString *TMShortList(NSArray<NSString *> *items, NSUInteger limit, NSUInteger maxChars) {
    if (items.count == 0) return @"(none)";
    NSMutableString *out = [NSMutableString string];
    NSUInteger count = MIN(items.count, limit);
    for (NSUInteger i = 0; i < count; i++) {
        if (i) [out appendString:@", "];
        [out appendString:items[i]];
        if (out.length >= maxChars) {
            [out appendString:@"…"];
            break;
        }
    }
    if (items.count > count && out.length < maxChars) {
        [out appendFormat:@" (+%lu more)", (unsigned long)(items.count - count)];
    }
    return out.length > maxChars ? [[out substringToIndex:maxChars] stringByAppendingString:@"…"] : out;
}

- (NSString *)descriptorDetailLineForPath:(NSString *)path {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *rawID = [NSString stringWithContentsOfFile:[path stringByAppendingPathComponent:kMarkerDescriptorID]
                                                encoding:NSUTF8StringEncoding error:nil];
    NSString *markerID = rawID ? [rawID stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;

    NSMutableArray<NSString *> *wallpaperIDs = [NSMutableArray array];
    NSMutableArray<NSString *> *screenClasses = [NSMutableArray array];
    NSMutableArray<NSString *> *productTypes = [NSMutableArray array];
    NSMutableArray<NSString *> *contentNames = [NSMutableArray array];
    NSMutableArray<NSString *> *userInfoIDs = [NSMutableArray array];
    NSMutableArray<NSString *> *suggestionStrings = [NSMutableArray array];

    NSDirectoryEnumerator<NSString *> *enumerator = [fm enumeratorAtPath:path];
    NSUInteger seen = 0;
    for (NSString *rel in enumerator) {
        if (++seen > 4000) break;
        if (![rel.lastPathComponent isEqualToString:kMarkerWallpaper]) continue;
        id plist = TMReadPlist([path stringByAppendingPathComponent:rel]);
        if (![plist isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *dict = plist;
        id ident = dict[@"identifier"];
        if (ident) [wallpaperIDs addObject:[NSString stringWithFormat:@"%@=%@", rel.lastPathComponent, TMDescribePlistValue(ident)]];
        id lsc = dict[@"logicalScreenClass"];
        if ([lsc isKindOfClass:NSString.class] && ![screenClasses containsObject:lsc]) [screenClasses addObject:lsc];
        id pts = dict[@"productTypes"];
        if ([pts isKindOfClass:NSArray.class]) {
            for (id pt in (NSArray *)pts) {
                if ([pt isKindOfClass:NSString.class] && ![productTypes containsObject:pt]) [productTypes addObject:pt];
            }
        }
    }

    id suggestion = TMReadPlist([path stringByAppendingPathComponent:kMarkerSuggestion]);
    if ([suggestion isKindOfClass:NSDictionary.class]) {
        id objects = ((NSDictionary *)suggestion)[@"$objects"];
        if ([objects isKindOfClass:NSArray.class]) {
            for (id obj in (NSArray *)objects) {
                if (![obj isKindOfClass:NSString.class]) continue;
                NSString *s = obj;
                if ([s isEqualToString:@"$null"]) continue;
                if ([s rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789."]].location != NSNotFound ||
                    [s rangeOfString:@"com.apple."].location != NSNotFound) {
                    [suggestionStrings addObject:s];
                }
                if (suggestionStrings.count >= 12) break;
            }
        }
    }

    NSString *versionsDir = [path stringByAppendingPathComponent:@"versions"];
    NSArray<NSString *> *versions = TMIsDirectory(versionsDir)
        ? [[fm contentsOfDirectoryAtPath:versionsDir error:nil] sortedArrayUsingSelector:@selector(compare:)] : @[];
    for (NSString *version in versions) {
        if ([version hasPrefix:@"."]) continue;
        NSString *contentsDir = [[versionsDir stringByAppendingPathComponent:version]
                                 stringByAppendingPathComponent:@"contents"];
        if (!TMIsDirectory(contentsDir)) continue;
        id userInfo = TMReadPlist([contentsDir stringByAppendingPathComponent:kMarkerUserInfo]);
        if ([userInfo isKindOfClass:NSDictionary.class]) {
            id value = ((NSDictionary *)userInfo)[@"wallpaperRepresentingIdentifier"];
            if (value) [userInfoIDs addObject:[NSString stringWithFormat:@"v%@=%@", version, TMDescribePlistValue(value)]];
        }
        NSArray<NSString *> *names = [[fm contentsOfDirectoryAtPath:contentsDir error:nil]
                                      sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *name in names) {
            if ([name isEqualToString:@".DS_Store"]) continue;
            [contentNames addObject:[NSString stringWithFormat:@"v%@/%@", version, name]];
        }
    }
    if (userInfoIDs.count == 0) {
        id legacyUserInfo = TMReadPlist([path stringByAppendingPathComponent:kMarkerUserInfo]);
        if ([legacyUserInfo isKindOfClass:NSDictionary.class]) {
            id value = ((NSDictionary *)legacyUserInfo)[@"wallpaperRepresentingIdentifier"];
            if (value) [userInfoIDs addObject:TMDescribePlistValue(value)];
        }
    }

    NSString *targetClass = [self resolvedScreenClassForRequest:@{} updateCache:NO];
    NSString *classText = screenClasses.count ? [screenClasses componentsJoinedByString:@","] : @"(missing)";
    if (targetClass.length && screenClasses.count && ![screenClasses containsObject:targetClass]) {
        classText = [classText stringByAppendingFormat:@" MISMATCH(target=%@)", targetClass];
    }
    NSString *productText = productTypes.count ? [productTypes componentsJoinedByString:@","] : @"(missing)";

    return [NSString stringWithFormat:@"id=%@ userInfo=%@ wallpaper=[%@] screenClass=%@ productTypes=[%@] suggestion=[%@] contents=[%@] size=%llu",
            markerID.length ? markerID : @"(missing)",
            userInfoIDs.count ? [userInfoIDs componentsJoinedByString:@","] : @"(missing)",
            TMShortList(wallpaperIDs, 6, 220),
            classText,
            productText,
            TMShortList(suggestionStrings, 8, 180),
            TMShortList(contentNames, 6, 260),
            TMDirectorySize(path)];
}

- (NSString *)datastoreSummaryForContainer:(NSString *)container {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = [container stringByAppendingPathComponent:@"Library/Application Support/PRBPosterExtensionDataStore"];
    if (!TMIsDirectory(root)) return [@"missing datastore root: " stringByAppendingString:root];
    NSMutableString *out = [NSMutableString string];
    NSArray<NSString *> *children = [[fm contentsOfDirectoryAtPath:root error:nil] sortedArrayUsingSelector:@selector(compare:)];
    [out appendFormat:@"root=%@\nchildren=%@\n", root, TMShortList(children, 16, 300)];
    for (NSString *child in children) {
        if ([child hasPrefix:@"."]) continue;
        NSString *dir = [root stringByAppendingPathComponent:child];
        if (!TMIsDirectory(dir)) continue;
        NSArray<NSString *> *items = [[fm contentsOfDirectoryAtPath:dir error:nil] sortedArrayUsingSelector:@selector(compare:)];
        NSMutableArray<NSString *> *itemDescriptions = [NSMutableArray array];
        for (NSString *item in items) {
            if ([item hasPrefix:@"."]) continue;
            NSString *itemPath = [dir stringByAppendingPathComponent:item];
            if (TMIsDirectory(itemPath)) {
                [itemDescriptions addObject:[item stringByAppendingString:@"/"]];
            } else {
                unsigned long long size = TMDirectorySize(itemPath);
                [itemDescriptions addObject:[NSString stringWithFormat:@"%@(%llu)", item, size]];
            }
        }
        [out appendFormat:@"%@: %@\n", child, TMShortList(itemDescriptions, 24, 500)];
    }
    return out;
}

/// Scans the user crash-report directories for PosterBoard / CollectionsPoster
/// entries. Reads a bounded head of the newest matching reports so the log
/// bundle shows whether the extension rejected a managed descriptor.
- (NSString *)crashReportSnapshot {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *dirs = @[
        @"/var/mobile/Library/Logs/CrashReporter",
        @"/var/mobile/Library/Logs/DiagnosticReports",
        @"/var/jb/var/mobile/Library/Logs/CrashReporter",
        @"/var/jb/var/mobile/Library/Logs/DiagnosticReports"
    ];
    NSArray<NSString *> *tokens = @[ @"collection", @"posterboard", @"poster", @"wallpaper" ];
    NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
    NSMutableArray<NSString *> *dirNotes = [NSMutableArray array];
    for (NSString *dir in dirs) {
        if (!TMIsDirectory(dir)) {
            [dirNotes addObject:[NSString stringWithFormat:@"%@: missing/unreadable", dir]];
            continue;
        }
        NSArray<NSString *> *children = [[fm contentsOfDirectoryAtPath:dir error:nil]
                                         sortedArrayUsingSelector:@selector(compare:)] ?: @[];
        NSUInteger matched = 0;
        for (NSString *name in children) {
            if ([name hasPrefix:@"."] || !TMIsSafeComponent(name)) continue;
            NSString *lower = name.lowercaseString;
            BOOL hit = NO;
            for (NSString *token in tokens) {
                if ([lower containsString:token]) { hit = YES; break; }
            }
            if (!hit) continue;
            NSString *full = [dir stringByAppendingPathComponent:name];
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
            if (![attrs[NSFileType] isEqualToString:NSFileTypeRegular]) continue;
            matched++;
            [candidates addObject:@{
                @"path": full,
                @"name": name,
                @"mtime": attrs[NSFileModificationDate] ?: [NSDate dateWithTimeIntervalSince1970:0],
                @"size": attrs[NSFileSize] ?: @0
            }];
        }
        [dirNotes addObject:[NSString stringWithFormat:@"%@: entries=%lu matched=%lu", dir, (unsigned long)children.count, (unsigned long)matched]];
    }
    [candidates sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"mtime"] compare:a[@"mtime"]];
    }];
    NSMutableString *out = [NSMutableString string];
    [out appendString:[dirNotes componentsJoinedByString:@"\n"]];
    [out appendString:@"\n"];
    if (candidates.count == 0) {
        [out appendString:@"(no matching crash logs)\n"];
        return out;
    }
    NSUInteger limit = MIN(candidates.count, (NSUInteger)12);
    [out appendFormat:@"matching reports: %lu (showing newest %lu)\n", (unsigned long)candidates.count, (unsigned long)limit];
    for (NSUInteger i = 0; i < limit; i++) {
        NSDictionary *c = candidates[i];
        NSString *full = c[@"path"];
        NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
        NSString *when = [fmt stringFromDate:c[@"mtime"]];
        unsigned long long size = [c[@"size"] unsignedLongLongValue];
        [out appendFormat:@"\n=== %@ (%@, %llu bytes) ===\n", c[@"name"], when, size];
        NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:full];
        if (!fh) {
            [out appendString:@"(unreadable)\n"];
            continue;
        }
        NSData *head = nil;
        @try { head = [fh readDataOfLength:(NSUInteger)MIN(size, (unsigned long long)(32 * 1024))]; }
        @catch (NSException *e) { head = nil; }
        @finally { [fh closeFile]; }
        if (!head.length) {
            [out appendString:@"(empty/unreadable)\n"];
            continue;
        }
        NSString *text = [[NSString alloc] initWithData:head encoding:NSUTF8StringEncoding];
        if (!text) text = [[NSString alloc] initWithData:head encoding:NSISOLatin1StringEncoding];
        if (text.length > 6000) text = [[text substringToIndex:6000] stringByAppendingString:@"\n…(truncated)"];
        [out appendString:text ?: @"(decode failed)"];
        if (![out hasSuffix:@"\n"]) [out appendString:@"\n"];
    }
    return out;
}

- (NSDictionary *)opCollectLogs:(NSDictionary *)request {
    NSDictionary *diag = [self opDiagnostics];
    if (![diag[@"ok"] boolValue]) return diag;
    NSError *err = nil;
    NSString *container = [self posterBoardContainer:&err];
    NSString *extRoot = container ? [self extensionsRootForContainer:container] : nil;
    NSFileManager *fm = NSFileManager.defaultManager;

    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ssZZZZZ";
    NSString *generated = [formatter stringFromDate:[NSDate date]];

    NSString *appVersion = TMTrimmedRequestString(request, @"appVersion") ?: @"?";
    NSString *appBuild = TMTrimmedRequestString(request, @"appBuild") ?: @"?";
    NSString *appIOS = TMTrimmedRequestString(request, @"appiOS") ?: @"?";
    NSString *appDevice = TMTrimmedRequestString(request, @"appDevice") ?: @"?";
    NSString *appScreen = TMTrimmedRequestString(request, @"appScreen") ?: @"?";
    NSString *appScreenClass = TMTrimmedRequestString(request, @"screenClass") ?: @"?";
    NSString *reason = TMTrimmedRequestString(request, @"reason") ?: @"manual";

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:@"=== Tendies Manager log bundle ==="];
    [lines addObject:[@"generated: " stringByAppendingString:generated]];
    [lines addObject:[@"reason: " stringByAppendingString:reason]];
    [lines addObject:[NSString stringWithFormat:@"app: %@ (%@) iOS=%@ device=%@ screen=%@ class=%@", appVersion, appBuild, appIOS, appDevice, appScreen, appScreenClass]];
    [lines addObject:[NSString stringWithFormat:@"daemon: %@ device: %@", TMDaemonVersion, TMDeviceSummary()]];
    [lines addObject:@""];
    [lines addObject:@"--- Diagnostics ---"];
    [lines addObject:[NSString stringWithFormat:@"daemon version: %@", diag[@"version"] ?: @"?"]];
    [lines addObject:[NSString stringWithFormat:@"device model: %@", diag[@"deviceModel"] ?: @"?"]];
    [lines addObject:[NSString stringWithFormat:@"screen class: %@", diag[@"screenClass"] ?: @"?"]];
    [lines addObject:[NSString stringWithFormat:@"manifest schema: %@", diag[@"manifestSchema"] ?: @"?"]];
    if ([diag[@"pbFound"] boolValue]) {
        [lines addObject:[NSString stringWithFormat:@"PosterBoard container: %@", diag[@"pbContainer"] ?: @"?"]];
    } else {
        [lines addObject:[NSString stringWithFormat:@"PosterBoard container: NOT FOUND (%@)", diag[@"pbError"] ?: @"no detail"]];
    }
    if ([diag[@"extensionsRoot"] isKindOfClass:NSString.class]) {
        [lines addObject:[NSString stringWithFormat:@"extensions root: %@ (%@)",
                          diag[@"extensionsRoot"], [diag[@"extensionsRootExists"] boolValue] ? @"present" : @"missing"]];
    }
    NSArray<NSDictionary *> *extensions = [diag[@"extensions"] isKindOfClass:NSArray.class] ? diag[@"extensions"] : @[];
    if (extensions.count == 0) [lines addObject:@"extensions: none"];
    for (NSDictionary *summary in extensions) {
        if (![summary isKindOfClass:NSDictionary.class]) continue;
        NSArray<NSString *> *ids = [summary[@"numericIDs"] isKindOfClass:NSArray.class] ? summary[@"numericIDs"] : @[];
        [lines addObject:[NSString stringWithFormat:@"extension %@: descriptors=%@ numericIDs=[%@] folders=[%@]",
                          summary[@"extension"] ?: @"?",
                          summary[@"descriptorCount"] ?: @0,
                          TMShortList(ids, 40, 500),
                          TMShortList([summary[@"folders"] isKindOfClass:NSArray.class] ? summary[@"folders"] : @[], 16, 320)]];
    }
    [lines addObject:[NSString stringWithFormat:@"manifest: packs=%@ entries=%@ live=%@ missing=%@",
                      diag[@"manifestPacks"] ?: @0, diag[@"manifestEntries"] ?: @0,
                      diag[@"liveManagedEntries"] ?: @0, diag[@"missingManagedEntries"] ?: @0]];
    NSDictionary *pc = [diag[@"prefsContainer"] isKindOfClass:NSDictionary.class] ? diag[@"prefsContainer"] : @{};
    NSDictionary *pg = [diag[@"prefsGlobal"] isKindOfClass:NSDictionary.class] ? diag[@"prefsGlobal"] : @{};
    [lines addObject:[NSString stringWithFormat:@"prefs container: exists=%@ reset=%@ locale=%@",
                      [pc[@"exists"] boolValue] ? @"yes" : @"no",
                      [pc[@"resetProtections"] boolValue] ? @"yes" : @"no",
                      [pc[@"localeDidChange"] boolValue] ? @"yes" : @"no"]];
    [lines addObject:[NSString stringWithFormat:@"prefs global: exists=%@ reset=%@ locale=%@",
                      [pg[@"exists"] boolValue] ? @"yes" : @"no",
                      [pg[@"resetProtections"] boolValue] ? @"yes" : @"no",
                      [pg[@"localeDidChange"] boolValue] ? @"yes" : @"no"]];
    [lines addObject:@""];
    [lines addObject:@"--- Health warnings ---"];
    NSArray<NSString *> *healthWarnings = [diag[@"healthWarnings"] isKindOfClass:NSArray.class]
        ? diag[@"healthWarnings"] : @[];
    if (healthWarnings.count == 0) {
        [lines addObject:@"(none)"];
    } else {
        for (NSString *warning in healthWarnings) [lines addObject:[@"- " stringByAppendingString:warning]];
    }
    [lines addObject:@""];
    [lines addObject:@"--- Datastore ---"];
    [lines addObject:container ? [self datastoreSummaryForContainer:container] : @"(no container)"];
    [lines addObject:@""];
    [lines addObject:@"--- PosterBoard SQLite snapshot ---"];
    NSDictionary *sqlite = [diag[@"sqlite"] isKindOfClass:NSDictionary.class] ? diag[@"sqlite"] : nil;
    [lines addObject:[sqlite[@"text"] isKindOfClass:NSString.class] ? sqlite[@"text"] : @"(no SQLite snapshot)"];
    [lines addObject:@""];
    [lines addObject:@"--- GalleryCache ---"];
    NSDictionary *galleryCache = [diag[@"galleryCache"] isKindOfClass:NSDictionary.class] ? diag[@"galleryCache"] : nil;
    [lines addObject:[galleryCache[@"text"] isKindOfClass:NSString.class] ? galleryCache[@"text"] : @"(no GalleryCache snapshot)"];
    [lines addObject:@""];
    [lines addObject:@"--- Installed manifest ---"];

    NSArray<NSDictionary *> *manifest = [self loadManifest];
    [lines addObject:[NSString stringWithFormat:@"manifest path: %@ entries=%lu", self.manifestPath, (unsigned long)manifest.count]];
    for (NSDictionary *record in manifest) {
        if (![record isKindOfClass:NSDictionary.class]) continue;
        NSArray *entries = [record[@"entries"] isKindOfClass:NSArray.class] ? record[@"entries"] : @[];
        [lines addObject:[NSString stringWithFormat:@"pack: name=%@ source=%@ target=%@ entries=%lu",
                          record[@"name"] ?: @"?", record[@"source"] ?: @"?", record[@"target"] ?: @"?", (unsigned long)entries.count]];
        for (NSDictionary *entry in entries) {
            if (![entry isKindOfClass:NSDictionary.class]) continue;
            NSString *ext = entry[@"extension"];
            NSString *folder = entry[@"folder"];
            if (![ext isKindOfClass:NSString.class] || ![folder isKindOfClass:NSString.class]) continue;
            NSString *path = [[[extRoot stringByAppendingPathComponent:ext]
                               stringByAppendingPathComponent:@"descriptors"]
                              stringByAppendingPathComponent:folder];
            if (TMIsDirectory(path)) {
                [lines addObject:[NSString stringWithFormat:@"  entry %@/%@: %@", ext, folder, [self descriptorDetailLineForPath:path]]];
                NSDictionary *inspection = [self inspectDescriptorAtPath:path];
                NSString *detail = [inspection[@"text"] isKindOfClass:NSString.class] ? inspection[@"text"] : nil;
                if (detail.length) {
                    for (NSString *detailLine in [detail componentsSeparatedByString:@"\n"]) {
                        [lines addObject:[@"    " stringByAppendingString:detailLine]];
                    }
                }
                NSArray<NSString *> *descriptorWarnings = [inspection[@"warnings"] isKindOfClass:NSArray.class]
                    ? inspection[@"warnings"] : @[];
                for (NSString *warning in descriptorWarnings) {
                    [lines addObject:[NSString stringWithFormat:@"    ! %@", warning]];
                }
            } else {
                [lines addObject:[NSString stringWithFormat:@"  entry %@/%@: MISSING", ext, folder]];
            }
        }
    }
    [lines addObject:@""];
    [lines addObject:@"--- Descriptor details (unmanaged included) ---"];
    for (NSDictionary *summary in extensions) {
        if (![summary isKindOfClass:NSDictionary.class]) continue;
        NSString *ext = summary[@"extension"];
        if (![ext isKindOfClass:NSString.class]) continue;
        NSString *descDir = [[extRoot stringByAppendingPathComponent:ext] stringByAppendingPathComponent:@"descriptors"];
        NSArray<NSString *> *folders = [[fm contentsOfDirectoryAtPath:descDir error:nil] sortedArrayUsingSelector:@selector(compare:)];
        NSUInteger shown = 0;
        for (NSString *folder in folders) {
            if ([folder hasPrefix:@"."] || !TMIsSafeComponent(folder)) continue;
            NSString *path = [descDir stringByAppendingPathComponent:folder];
            if (!TMIsDirectory(path)) continue;
            if (shown >= 24) {
                [lines addObject:[NSString stringWithFormat:@"  %@: … more descriptors omitted", ext]];
                break;
            }
            [lines addObject:[NSString stringWithFormat:@"  %@/%@: %@", ext, folder, [self descriptorDetailLineForPath:path]]];
            // Stock Collections descriptors carry the galleryOptions shape the
            // picker expects; dump their internals too so the next report shows
            // exactly what a complete archive looks like on this device.
            if ([ext isEqualToString:kExtCollections] || [ext isEqualToString:kExtCollectionsModern]) {
                NSDictionary *inspection = [self inspectDescriptorAtPath:path];
                NSString *detail = [inspection[@"text"] isKindOfClass:NSString.class] ? inspection[@"text"] : nil;
                if (detail.length) {
                    for (NSString *detailLine in [detail componentsSeparatedByString:@"\n"]) {
                        [lines addObject:[@"    " stringByAppendingString:detailLine]];
                    }
                }
            }
            shown++;
        }
        if (shown == 0) [lines addObject:[NSString stringWithFormat:@"  %@: (no descriptor folders)", ext]];
    }
    [lines addObject:@""];
    [lines addObject:@"--- Crash logs (CollectionsPoster/PosterBoard) ---"];
    [lines addObject:[self crashReportSnapshot]];
    [lines addObject:@""];
    [lines addObject:@"--- tendiesd.log tail (max 192 KiB) ---"];
    [lines addObject:TMTailFile(@"/var/jb/var/log/tendiesd.log", (NSUInteger)(192 * 1024))];

    NSString *text = [lines componentsJoinedByString:@"\n"];
    NSUInteger maxBundleBytes = 900 * 1024;
    NSData *bundleData = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (bundleData.length > maxBundleBytes) {
        NSData *cut = [bundleData subdataWithRange:NSMakeRange(0, maxBundleBytes)];
        NSString *prefix = [[NSString alloc] initWithData:cut encoding:NSUTF8StringEncoding];
        if (!prefix) {
            NSUInteger cutLen = maxBundleBytes;
            while (cutLen > 0 && ((const uint8_t *)bundleData.bytes)[cutLen] & 0xC0) cutLen--;
            prefix = [[NSString alloc] initWithData:[bundleData subdataWithRange:NSMakeRange(0, cutLen)]
                                           encoding:NSUTF8StringEncoding];
        }
        text = [NSString stringWithFormat:@"%@\n\n[log bundle truncated at %lu bytes; original %lu bytes]",
                prefix.length ? prefix : @"", (unsigned long)maxBundleBytes, (unsigned long)bundleData.length];
    }
    return @{ @"ok": @YES, @"text": text, @"generated": generated, @"version": TMDaemonVersion, @"reason": reason };
}

- (NSDictionary *)opLogTail:(NSDictionary *)request {
    static NSString *const logPath = @"/var/jb/var/log/tendiesd.log";
    NSInteger requested = 160;
    id rawLines = request[@"lines"];
    if ([rawLines isKindOfClass:NSNumber.class]) requested = [rawLines integerValue];
    else if ([rawLines isKindOfClass:NSString.class]) requested = [rawLines integerValue];
    requested = MAX((NSInteger)20, MIN(requested, (NSInteger)800));

    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:logPath error:nil];
    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    NSString *tail = TMTailFile(logPath, 256u * 1024u);
    NSArray<NSString *> *allLines = [tail componentsSeparatedByString:@"\n"];
    NSMutableArray<NSString *> *trimmed = [allLines mutableCopy];
    // Drop the empty trailing element produced by a final newline.
    if (trimmed.count > 0 && [trimmed.lastObject length] == 0) [trimmed removeLastObject];
    NSUInteger start = trimmed.count > (NSUInteger)requested ? trimmed.count - (NSUInteger)requested : 0;
    NSMutableArray<NSString *> *kept = [NSMutableArray array];
    for (NSUInteger i = start; i < trimmed.count; i++) [kept addObject:trimmed[i]];
    NSString *text = [kept componentsJoinedByString:@"\n"];
    if (text.length) text = [text stringByAppendingString:@"\n"];

    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    fmt.dateFormat = @"yyyy-MM-dd'T'HH:mm:ssZZZZZ";
    NSDate *mtime = attrs[NSFileModificationDate];
    return @{ @"ok": @YES,
              @"path": logPath,
              @"text": text,
              @"lines": @(kept.count),
              @"size": @(size),
              @"mtime": mtime ? [fmt stringFromDate:mtime] : [NSNull null] };
}

#pragma mark - Install

- (void)removeEntries:(NSArray<NSDictionary *> *)entries extensionsRoot:(NSString *)extRoot {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSDictionary *entry in entries) {
        NSString *ext = entry[@"extension"];
        NSString *folder = entry[@"folder"];
        if (!TMIsSafeExtension(ext) || !TMIsSafeComponent(folder)) continue;
        NSString *descDir = [[extRoot stringByAppendingPathComponent:ext] stringByAppendingPathComponent:@"descriptors"];
        NSString *path = [descDir stringByAppendingPathComponent:folder];
        if (!TMPathInside(path, descDir) || [path.stringByStandardizingPath isEqualToString:descDir.stringByStandardizingPath]) continue;
        [fm removeItemAtPath:path error:nil];
    }
}

- (NSDictionary *)opInstall:(NSDictionary *)request {
    NSTimeInterval tInstallStart = [NSDate timeIntervalSinceReferenceDate];
    NSString *inputPath = request[@"path"];
    if (![inputPath isKindOfClass:NSString.class] || inputPath.length == 0) {
        return @{ @"ok": @NO, @"error": @"Missing file path." };
    }
    NSString *path = inputPath.stringByStandardizingPath;
    NSArray<NSString *> *allowedPrefixes = @[
        @"/var/mobile/", @"/private/var/mobile/",
        @"/var/tmp/", @"/private/var/tmp/",
        @"/tmp/", @"/private/tmp/",
        @"/var/jb/", @"/private/var/jb/",
        @"/var/folders/", @"/private/var/folders/"
    ];
    BOOL allowedLocation = NO;
    for (NSString *prefix in allowedPrefixes) {
        if ([path hasPrefix:prefix]) { allowedLocation = YES; break; }
    }
    if (!allowedLocation) {
        NSLog(@"[tendiesd] rejected import path %@ (from %@)", path, inputPath);
        return @{ @"ok": @NO, @"error": [NSString stringWithFormat:@"The selected file is outside the allowed import locations: %@", path] };
    }
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) {
        return @{ @"ok": @NO, @"error": @"The selected file does not exist or is not a regular file." };
    }
    if (st.st_size <= 0) {
        return @{ @"ok": @NO, @"error": @"The selected file is empty." };
    }
    if ((unsigned long long)st.st_size > kMaxTendiesFileBytes) {
        return @{ @"ok": @NO, @"error": @"The selected file exceeds the 1 GB limit." };
    }

    NSString *displayName = [request[@"name"] isKindOfClass:NSString.class] ? request[@"name"] : nil;
    displayName = [displayName stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (displayName.length == 0) {
        displayName = path.lastPathComponent.stringByDeletingPathExtension;
    }
    if (displayName.length == 0) displayName = @"Untitled wallpaper";
    if (displayName.length > 120) displayName = [displayName substringToIndex:120];

    NSError *err = nil;
    NSString *container = [self posterBoardContainer:&err];
    if (!container) return @{ @"ok": @NO, @"error": TMExtractErrorMessage(err) };
    NSString *extRoot = [self extensionsRootForContainer:container];
    if (!TMIsDirectory(extRoot)) {
        return @{ @"ok": @NO, @"error": @"PosterBoard's extension store is missing. Open the wallpaper picker once, then try again." };
    }

    NSString *staging = [self.tmpDirectory stringByAppendingPathComponent:[@"import-" stringByAppendingString:TMNewUUID()]];
    NSFileManager *fm = NSFileManager.defaultManager;
    void (^cleanup)(void) = ^{ [fm removeItemAtPath:staging error:nil]; };

    if (![fm createDirectoryAtPath:staging withIntermediateDirectories:YES attributes:nil error:&err]) {
        cleanup();
        return @{ @"ok": @NO, @"error": TMExtractErrorMessage(err) };
    }
    NSTimeInterval tExtract = [NSDate timeIntervalSinceReferenceDate];
    if (!TMZipExtract(path, staging, &err)) {
        cleanup();
        return @{ @"ok": @NO, @"error": [@"Could not unpack .tendies: " stringByAppendingString:TMExtractErrorMessage(err)] };
    }
    long long extractMs = TMMsSince(tExtract);

    NSTimeInterval tFind = [NSDate timeIntervalSinceReferenceDate];
    NSArray<NSDictionary *> *descriptors = [self findDescriptorsInRoot:staging error:&err];
    if (!descriptors) {
        cleanup();
        return @{ @"ok": @NO, @"error": TMExtractErrorMessage(err) };
    }
    long long findMs = TMMsSince(tFind);
    long long prepMs = 0;
    long long copyMs = 0;

    uid_t uid; gid_t gid;
    TMGetOwner(container, &uid, &gid);

    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    NSMutableArray<NSString *> *warnings = [NSMutableArray array];
    NSMutableArray<NSString *> *failures = [NSMutableArray array];
    NSMutableSet<NSString *> *seenFolders = [NSMutableSet set];
    NSMutableSet<NSString *> *usedIDs = [self collectDescriptorIdentifiersInExtensionsRoot:extRoot];
    NSArray *existingManifest = [self loadManifest];
    NSSet<NSString *> *managedPaths = [self managedDescriptorPathsFromRecords:existingManifest
                                                                extensionsRoot:extRoot];
    NSString *screenClass = [self resolvedScreenClassForRequest:request updateCache:YES];
    NSString *deviceModel = [self resolvedDeviceModelForRequest:request updateCache:NO];
    if (!TMIsValidScreenClass(screenClass)) {
        screenClass = nil;
        [warnings addObject:@"Screen class could not be determined; wallpaper was kept in its original screen class."];
        NSLog(@"[tendiesd] install without screen class: model=%@", deviceModel ?: @"?");
    }

    for (NSDictionary *desc in descriptors) {
        NSTimeInterval tPrep = [NSDate timeIntervalSinceReferenceDate];
        NSString *sourceFolder = desc[@"url"];
        NSString *ext = desc[@"ext"];

        if (!TMIsSafeExtension(ext)) {
            [failures addObject:[NSString stringWithFormat:@"Unsupported target extension %@", ext]];
            continue;
        }
        NSString *primaryExtDir = [extRoot stringByAppendingPathComponent:ext];
        if (!TMIsDirectory(primaryExtDir)) {
            [failures addObject:[NSString stringWithFormat:@"Target extension %@ is not installed on this device.", ext]];
            continue;
        }

        NSMutableArray<NSString *> *targets = [NSMutableArray arrayWithObject:ext];
        if ([ext isEqualToString:kExtCollections] && TMIsDirectory([extRoot stringByAppendingPathComponent:kExtCollectionsModern])) {
            [targets addObject:kExtCollectionsModern];
        } else if ([ext isEqualToString:kExtMercury] && TMIsDirectory([extRoot stringByAppendingPathComponent:kExtMercuryModern])) {
            [targets addObject:kExtMercuryModern];
        }

        if (screenClass.length) {
            BOOL adapted = NO;
            NSError *adaptErr = nil;
            if (![self adaptScreenClassInFolder:sourceFolder
                                    targetClass:screenClass
                                    deviceModel:deviceModel
                                     oldClasses:nil
                                        changed:&adapted
                                          error:&adaptErr]) {
                [failures addObject:[NSString stringWithFormat:@"Could not adapt screen class for descriptor %@: %@",
                                     sourceFolder.lastPathComponent, TMExtractErrorMessage(adaptErr)]];
                continue;
            }
            if (adapted) {
                NSLog(@"[tendiesd] adapted descriptor screenClass=%@ model=%@ folder=%@",
                      screenClass, deviceModel ?: @"?", sourceFolder.lastPathComponent);
            }
        }

        NSString *oldID = [self numericDescriptorIDInFolder:sourceFolder];
        NSString *newID = nil;
        if (oldID) {
            newID = [self freshDescriptorIDAvoiding:usedIDs];
            if (!newID) {
                [failures addObject:[NSString stringWithFormat:@"Could not assign a unique 5-digit identifier to descriptor %@.",
                                     sourceFolder.lastPathComponent]];
                continue;
            }
            [usedIDs addObject:newID];
        }
        if (![self rewriteIdentifiersInFolder:sourceFolder newID:newID ?: @""]) {
            [failures addObject:[NSString stringWithFormat:@"Could not assign a unique identifier to descriptor %@.", sourceFolder.lastPathComponent]];
            continue;
        }
        if ([ext isEqualToString:kExtCollections] || [ext isEqualToString:kExtCollectionsModern]) {
            BOOL normalized = NO;
            NSError *normErr = nil;
            if (![self normalizeCollectionsDescriptorAtPath:sourceFolder
                                                 displayName:displayName
                                         fallbackScreenClass:screenClass
                                               skipPaths:managedPaths
                                              extensionsRoot:extRoot
                                                     changed:&normalized
                                                       error:&normErr]) {
                [failures addObject:[NSString stringWithFormat:@"Could not normalize Collections descriptor %@: %@",
                                     sourceFolder.lastPathComponent, TMExtractErrorMessage(normErr)]];
                continue;
            }
            if (normalized) {
                NSLog(@"[tendiesd] normalized Collections descriptor folder=%@ name=%@",
                      sourceFolder.lastPathComponent, displayName);
            }
        }
        prepMs += TMMsSince(tPrep);

        NSString *folderName = TMNewUUID();
        NSMutableArray<NSDictionary *> *descriptorEntries = [NSMutableArray array];
        BOOL primaryOK = NO;

        for (NSUInteger t = 0; t < targets.count; t++) {
            NSString *targetExt = targets[t];
            NSString *descDir = [[extRoot stringByAppendingPathComponent:targetExt]
                                 stringByAppendingPathComponent:@"descriptors"];
            NSError *dirErr = nil;
            if (![fm createDirectoryAtPath:descDir withIntermediateDirectories:YES attributes:nil error:&dirErr]) {
                [failures addObject:[NSString stringWithFormat:@"Could not create %@: %@", descDir, TMExtractErrorMessage(dirErr)]];
                continue;
            }
            chown(descDir.fileSystemRepresentation, uid, gid);
            chmod(descDir.fileSystemRepresentation, 0755);

            NSString *dest = [descDir stringByAppendingPathComponent:folderName];
            NSError *copyErr = nil;
            NSTimeInterval tCopy = [NSDate timeIntervalSinceReferenceDate];
            BOOL copied = [self copyTree:sourceFolder to:dest uid:uid gid:gid error:&copyErr];
            copyMs += TMMsSince(tCopy);
            if (copied) {
                NSDictionary *entry = @{ @"extension": targetExt, @"folder": folderName };
                NSLog(@"[tendiesd] installed descriptor ext=%@ folder=%@ id=%@", targetExt, folderName, newID ?: @"(symbolic)");
                if (t == 0) {
                    descriptorEntries = [NSMutableArray arrayWithObject:entry];
                    primaryOK = YES;
                } else {
                    [descriptorEntries addObject:entry];
                }
            } else if (t == 0) {
                [failures addObject:[NSString stringWithFormat:@"Copy to %@ failed: %@", targetExt, TMExtractErrorMessage(copyErr)]];
            } else {
                [warnings addObject:[NSString stringWithFormat:@"Secondary copy to %@ failed: %@", targetExt, TMExtractErrorMessage(copyErr)]];
            }
        }

        if (primaryOK) {
            [entries addObjectsFromArray:descriptorEntries];
            [seenFolders addObject:folderName];
        }
    }

    if (entries.count == 0) {
        cleanup();
        NSString *detail = failures.count ? [failures componentsJoinedByString:@"\n"] : @"No usable descriptors were installed.";
        return @{ @"ok": @NO, @"error": detail, @"warnings": warnings };
    }

    id installedAt = nil;
    NSString *recordID = TMNewUUID();
    NSString *primaryTarget = entries.firstObject[@"extension"];
    NSMutableDictionary *record = [@{
        @"id": recordID,
        @"name": displayName,
        @"source": path.lastPathComponent,
        @"installedAt": @((long long)time(NULL)),
        @"target": primaryTarget,
        @"entries": entries
    } mutableCopy];
    if (screenClass.length) record[@"screenClass"] = screenClass;
    if (deviceModel.length) record[@"deviceModel"] = deviceModel;
    NSMutableArray *manifest = [self loadManifest];
    [manifest addObject:record];
    if (![self saveManifest:manifest]) {
        [self removeEntries:entries extensionsRoot:extRoot];
        cleanup();
        return @{ @"ok": @NO, @"error": @"Failed to write the installed-wallpapers manifest." };
    }

    BOOL staleConfigChanged = NO;
    NSError *staleConfigErr = nil;
    if (![self refreshStaleConfigurationsForRecords:manifest
                                     extensionsRoot:extRoot
                                            changed:&staleConfigChanged
                                              error:&staleConfigErr]) {
        NSString *detail = TMExtractErrorMessage(staleConfigErr);
        [warnings addObject:[NSString stringWithFormat:@"Could not refresh a stale active poster configuration: %@", detail]];
        NSLog(@"[tendiesd] install stale configuration refresh failed: %@", detail);
    } else if (staleConfigChanged) {
        NSLog(@"[tendiesd] install refreshed stale active configuration copies");
    }

    NSTimeInterval tReload = [NSDate timeIntervalSinceReferenceDate];
    int killed = [self reloadPosterBoardForContainer:container];
    long long reloadMs = TMMsSince(tReload);
    long long totalMs = TMMsSince(tInstallStart);
    NSLog(@"[tendiesd] install complete name=%@ source=%@ descriptors=%lu entries=%lu killedPosterBoard=%d",
          displayName, path.lastPathComponent, (unsigned long)seenFolders.count, (unsigned long)entries.count, killed);
    NSLog(@"[tendiesd] install timing ms: extract=%lld find=%lld prep=%lld copy=%lld reload=%lld total=%lld",
          extractMs, findMs, prepMs, copyMs, reloadMs, totalMs);
    cleanup();
    installedAt = record[@"installedAt"];

    NSMutableDictionary *recordResp = [@{
        @"id": recordID,
        @"name": displayName,
        @"descriptorCount": @(seenFolders.count),
        @"installedCount": @(entries.count),
        @"target": primaryTarget,
        @"installedAt": installedAt
    } mutableCopy];
    if (screenClass.length) recordResp[@"screenClass"] = screenClass;
    if (deviceModel.length) recordResp[@"deviceModel"] = deviceModel;
    NSMutableDictionary *resp = [@{
        @"ok": @YES,
        @"record": recordResp,
        @"killedPosterBoard": @(killed),
        @"respringRequired": @(killed == 0)
    } mutableCopy];
    if (warnings.count) resp[@"warnings"] = warnings;
    if (failures.count) resp[@"failures"] = failures;
    return resp;
}

#pragma mark - List

- (NSString *)uniqueLabelsForExtensions:(NSSet<NSString *> *)extensions {
    NSMutableArray<NSString *> *labels = [NSMutableArray array];
    for (NSString *ext in extensions) {
        NSString *label = TMLabelForExtension(ext);
        if (![labels containsObject:label]) [labels addObject:label];
    }
    [labels sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    return [labels componentsJoinedByString:@" + "];
}

- (NSDictionary *)opList:(NSDictionary *)request {
    id sizesValue = request[@"sizes"];
    BOOL includeSizes = [sizesValue isKindOfClass:NSNumber.class] ? [sizesValue boolValue] : YES;
    NSError *err = nil;
    NSString *container = [self posterBoardContainer:&err];
    if (!container) return @{ @"ok": @NO, @"error": TMExtractErrorMessage(err), @"pbFound": @NO };
    NSString *extRoot = [self extensionsRootForContainer:container];
    NSFileManager *fm = NSFileManager.defaultManager;

    NSMutableArray *manifest = [self loadManifest];
    BOOL manifestChanged = NO;
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSMutableSet<NSString *> *managedKeys = [NSMutableSet set];

    for (NSInteger i = 0; i < (NSInteger)manifest.count; i++) {
        NSDictionary *record = manifest[i];
        NSArray *entries = [record[@"entries"] isKindOfClass:NSArray.class] ? record[@"entries"] : nil;
        if (![record isKindOfClass:NSDictionary.class] || !entries) {
            [manifest removeObjectAtIndex:i];
            i--;
            manifestChanged = YES;
            continue;
        }
        NSMutableArray<NSDictionary *> *live = [NSMutableArray array];
        NSMutableSet<NSString *> *extensions = [NSMutableSet set];
        NSMutableSet<NSString *> *folderNames = [NSMutableSet set];
        unsigned long long size = 0;
        for (NSDictionary *entry in entries) {
            if (![entry isKindOfClass:NSDictionary.class]) continue;
            NSString *ext = entry[@"extension"];
            NSString *folder = entry[@"folder"];
            if (!TMIsSafeExtension(ext) || !TMIsSafeComponent(folder)) continue;
            NSString *path = [[[extRoot stringByAppendingPathComponent:ext]
                               stringByAppendingPathComponent:@"descriptors"]
                              stringByAppendingPathComponent:folder];
            if (!TMPathInside(path, [[extRoot stringByAppendingPathComponent:ext]
                                      stringByAppendingPathComponent:@"descriptors"])) continue;
            if (!TMIsDirectory(path)) continue;
            [live addObject:entry];
            [extensions addObject:ext];
            if (![folderNames containsObject:folder]) {
                [folderNames addObject:folder];
                if (includeSizes) size += TMDirectorySize(path);
            }
            [managedKeys addObject:[NSString stringWithFormat:@"%@|%@", ext, folder]];
        }
        if (live.count == 0) {
            [manifest removeObjectAtIndex:i];
            i--;
            manifestChanged = YES;
            continue;
        }
        if (live.count != entries.count) {
            NSMutableDictionary *updated = [record mutableCopy];
            updated[@"entries"] = live;
            manifest[i] = updated;
            record = updated;
            manifestChanged = YES;
        }
        NSString *recordID = [record[@"id"] isKindOfClass:NSString.class] ? record[@"id"] : @"";
        if (recordID.length == 0) continue;
        NSNumber *installedAt = [record[@"installedAt"] isKindOfClass:NSNumber.class] ? record[@"installedAt"] : @0;
        NSArray<NSString *> *sortedFolders = [folderNames.allObjects sortedArrayUsingSelector:@selector(compare:)];
        [items addObject:@{
            @"key": [@"m:" stringByAppendingString:recordID],
            @"name": [record[@"name"] isKindOfClass:NSString.class] ? record[@"name"] : @"Wallpaper",
            @"managed": @YES,
            @"target": [record[@"target"] isKindOfClass:NSString.class] ? record[@"target"] : kExtCollections,
            @"label": [self uniqueLabelsForExtensions:extensions],
            @"installedAt": installedAt,
            @"descriptorCount": @(folderNames.count),
            @"folders": sortedFolders,
            @"extensions": extensions.allObjects,
            @"size": @(size),
            @"source": [record[@"source"] isKindOfClass:NSString.class] ? record[@"source"] : @""
        }];
    }
    if (manifestChanged) [self saveManifest:manifest];

    [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"installedAt"] compare:a[@"installedAt"]];
    }];

    NSMutableArray<NSDictionary *> *unmanaged = [NSMutableArray array];
    NSArray<NSString *> *extDirs = [fm contentsOfDirectoryAtPath:extRoot error:nil];
    for (NSString *ext in extDirs) {
        if (!TMIsSafeExtension(ext)) continue;
        NSString *descDir = [[extRoot stringByAppendingPathComponent:ext] stringByAppendingPathComponent:@"descriptors"];
        if (!TMIsDirectory(descDir)) continue;
        NSArray<NSString *> *folders = [fm contentsOfDirectoryAtPath:descDir error:nil];
        for (NSString *folder in folders) {
            if ([folder hasPrefix:@"."]) continue;
            if (!TMIsSafeComponent(folder)) continue;
            NSString *path = [descDir stringByAppendingPathComponent:folder];
            if (!TMIsDirectory(path)) continue;
            if ([managedKeys containsObject:[NSString stringWithFormat:@"%@|%@", ext, folder]]) continue;
            NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
            NSDate *modDate = attrs[NSFileModificationDate] ?: [NSDate date];
            [unmanaged addObject:@{
                @"key": [NSString stringWithFormat:@"u:%@:%@", ext, folder],
                @"name": folder,
                @"managed": @NO,
                @"target": ext,
                @"label": TMLabelForExtension(ext),
                @"installedAt": @((long long)[modDate timeIntervalSince1970]),
                @"descriptorCount": @1,
                @"folders": @[ folder ],
                @"extensions": @[ ext ],
                @"size": includeSizes ? @(TMDirectorySize(path)) : @0,
                @"source": @""
            }];
        }
    }
    [unmanaged sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult r = [a[@"label"] compare:b[@"label"]];
        return r != NSOrderedSame ? r : [a[@"name"] compare:b[@"name"]];
    }];

    return @{
        @"ok": @YES,
        @"daemonVersion": TMDaemonVersion,
        @"pbContainer": container,
        @"items": items,
        @"unmanaged": unmanaged
    };
}

#pragma mark - Remove

- (NSDictionary *)opRemove:(NSDictionary *)request {
    id keysObj = request[@"keys"];
    if (![keysObj isKindOfClass:NSArray.class] || ((NSArray *)keysObj).count == 0) {
        return @{ @"ok": @NO, @"error": @"No wallpaper keys were given." };
    }
    NSArray *keys = keysObj;
    if (keys.count > 2000) return @{ @"ok": @NO, @"error": @"Too many keys in one request." };

    NSError *err = nil;
    NSString *container = [self posterBoardContainer:&err];
    if (!container) return @{ @"ok": @NO, @"error": TMExtractErrorMessage(err) };
    NSString *extRoot = [self extensionsRootForContainer:container];
    NSFileManager *fm = NSFileManager.defaultManager;

    NSMutableArray *manifest = [self loadManifest];
    NSMutableArray<NSString *> *errors = [NSMutableArray array];
    int removed = 0;

    for (id keyObj in keys) {
        if (![keyObj isKindOfClass:NSString.class]) {
            [errors addObject:@"Invalid key."];
            continue;
        }
        NSString *key = keyObj;
        if ([key hasPrefix:@"m:"]) {
            NSString *recordID = [key substringFromIndex:2];
            NSInteger idx = NSNotFound;
            for (NSInteger i = 0; i < (NSInteger)manifest.count; i++) {
                if ([manifest[i][@"id"] isEqual:recordID]) { idx = i; break; }
            }
            if (idx == NSNotFound) {
                [errors addObject:@"Wallpaper was already removed."];
                continue;
            }
            NSDictionary *record = manifest[idx];
            NSArray *entries = [record[@"entries"] isKindOfClass:NSArray.class] ? record[@"entries"] : @[];
            int before = removed;
            for (NSDictionary *entry in entries) {
                if (![entry isKindOfClass:NSDictionary.class]) continue;
                NSString *ext = entry[@"extension"];
                NSString *folder = entry[@"folder"];
                if (!TMIsSafeExtension(ext) || !TMIsSafeComponent(folder)) continue;
                NSString *descDir = [[extRoot stringByAppendingPathComponent:ext] stringByAppendingPathComponent:@"descriptors"];
                NSString *path = [descDir stringByAppendingPathComponent:folder];
                if (!TMPathInside(path, descDir) || [path.stringByStandardizingPath isEqualToString:descDir.stringByStandardizingPath]) continue;
                if ([fm removeItemAtPath:path error:nil]) removed++;
            }
            [manifest removeObjectAtIndex:idx];
            if (removed == before && errors.count == 0) {
                [errors addObject:@"Files for that wallpaper were already gone."];
            }
        } else if ([key hasPrefix:@"u:"]) {
            NSString *rest = [key substringFromIndex:2];
            NSRange colon = [rest rangeOfString:@":"];
            if (colon.location == NSNotFound) {
                [errors addObject:@"Invalid descriptor key."];
                continue;
            }
            NSString *ext = [rest substringToIndex:colon.location];
            NSString *folder = [rest substringFromIndex:colon.location + 1];
            if (!TMIsSafeExtension(ext) || !TMIsSafeComponent(folder)) {
                [errors addObject:@"Invalid descriptor key."];
                continue;
            }
            NSString *descDir = [[extRoot stringByAppendingPathComponent:ext] stringByAppendingPathComponent:@"descriptors"];
            NSString *path = [descDir stringByAppendingPathComponent:folder];
            if (!TMPathInside(path, descDir) || [path.stringByStandardizingPath isEqualToString:descDir.stringByStandardizingPath]) {
                [errors addObject:@"Refusing to remove a path outside PosterBoard's descriptor store."];
                continue;
            }
            NSError *rmErr = nil;
            if ([fm removeItemAtPath:path error:&rmErr]) {
                removed++;
            } else {
                [errors addObject:[NSString stringWithFormat:@"Could not remove %@: %@", folder, TMExtractErrorMessage(rmErr)]];
            }
        } else {
            [errors addObject:@"Unknown key format."];
        }
    }

    [self saveManifest:manifest];
    int killed = 0;
    if (removed > 0) {
        NSLog(@"[tendiesd] removed %d descriptor(s) keys=%lu errors=%lu", removed, (unsigned long)keys.count, (unsigned long)errors.count);
        killed = [self reloadPosterBoardForContainer:container];
    }
    NSMutableDictionary *resp = [@{
        @"ok": @YES,
        @"removed": @(removed),
        @"killedPosterBoard": @(killed),
        @"respringRequired": @(removed > 0 && killed == 0)
    } mutableCopy];
    if (errors.count) resp[@"errors"] = errors;
    return resp;
}

#pragma mark - Reset

- (NSDictionary *)opReset:(NSDictionary *)request {
    NSString *scope = [request[@"scope"] isKindOfClass:NSString.class] ? request[@"scope"] : @"managed";
    NSError *err = nil;
    NSString *container = [self posterBoardContainer:&err];
    if (!container) return @{ @"ok": @NO, @"error": TMExtractErrorMessage(err) };
    NSString *extRoot = [self extensionsRootForContainer:container];
    NSFileManager *fm = NSFileManager.defaultManager;
    int removed = 0;

    if ([scope isEqualToString:@"managed"]) {
        NSMutableArray *manifest = [self loadManifest];
        for (NSDictionary *record in manifest) {
            NSArray *entries = [record[@"entries"] isKindOfClass:NSArray.class] ? record[@"entries"] : @[];
            for (NSDictionary *entry in entries) {
                if (![entry isKindOfClass:NSDictionary.class]) continue;
                NSString *ext = entry[@"extension"];
                NSString *folder = entry[@"folder"];
                if (!TMIsSafeExtension(ext) || !TMIsSafeComponent(folder)) continue;
                NSString *descDir = [[extRoot stringByAppendingPathComponent:ext] stringByAppendingPathComponent:@"descriptors"];
                NSString *path = [descDir stringByAppendingPathComponent:folder];
                if (!TMPathInside(path, descDir) || [path.stringByStandardizingPath isEqualToString:descDir.stringByStandardizingPath]) continue;
                if ([fm removeItemAtPath:path error:nil]) removed++;
            }
        }
        [self saveManifest:@[]];
        int killed = 0;
        if (removed > 0) {
            NSLog(@"[tendiesd] reset managed removed=%d", removed);
            killed = [self reloadPosterBoardForContainer:container];
        }
        return @{
            @"ok": @YES,
            @"removed": @(removed),
            @"killedPosterBoard": @(killed),
            @"respringRequired": @(removed > 0 && killed == 0)
        };
    } else if ([scope isEqualToString:@"collections"]) {
        // Collections refresh is non-destructive: stock and user descriptors
        // stay in place; merge PosterBoard's reload flags and restart it.
        BOOL staleChanged = NO;
        NSError *staleErr = nil;
        if (![self refreshStaleConfigurationsForRecords:[self loadManifest]
                                         extensionsRoot:extRoot
                                                changed:&staleChanged
                                                  error:&staleErr]) {
            NSLog(@"[tendiesd] reset collections stale configuration refresh failed: %@",
                  TMExtractErrorMessage(staleErr));
        } else if (staleChanged) {
            NSLog(@"[tendiesd] reset collections refreshed stale active configuration copies");
        }
        NSLog(@"[tendiesd] reset collections refresh requested");
        int killed = [self reloadPosterBoardForContainer:container];
        return @{ @"ok": @YES, @"removed": @0, @"refreshed": @YES, @"killedPosterBoard": @(killed) };
    }
    return @{ @"ok": @NO, @"error": @"Unknown reset scope." };
}

#pragma mark - Respring

- (NSDictionary *)opRespring {
    NSTimeInterval start = [NSDate timeIntervalSinceReferenceDate];
    NSString *method = nil;
    NSLog(@"[tendiesd] respring requested");
    int result = TMRespringSpringBoard(&method);
    long long elapsedMs = (long long)(([NSDate timeIntervalSinceReferenceDate] - start) * 1000.0);
    if (result == 0) {
        NSLog(@"[tendiesd] respring failed method=%@ elapsedMs=%lld", method ?: @"none", elapsedMs);
        return @{ @"ok": @NO,
                  @"error": @"Could not restart SpringBoard.",
                  @"method": method ?: @"none",
                  @"elapsedMs": @(elapsedMs) };
    }
    NSLog(@"[tendiesd] respring sent method=%@ count=%d elapsedMs=%lld", method ?: @"?", result, elapsedMs);
    return @{ @"ok": @YES,
              @"killed": @(result),
              @"method": method ?: @"?",
              @"elapsedMs": @(elapsedMs) };
}

#pragma mark - Dispatch

- (NSDictionary *)handleRequest:(NSDictionary *)request {
    if (![request isKindOfClass:NSDictionary.class]) {
        return @{ @"ok": @NO, @"error": @"Request must be a JSON object." };
    }
    NSString *op = request[@"op"];
    if (![op isKindOfClass:NSString.class]) {
        return @{ @"ok": @NO, @"error": @"Request is missing an op." };
    }
    @synchronized (self) {
        @try {
            [self updateIdentityCacheWithRequest:request];
            [self migrateLegacyInstallsIfNeeded];
            if ([op isEqualToString:@"status"]) return [self opStatus];
            if ([op isEqualToString:@"diagnostics"]) return [self opDiagnostics];
            if ([op isEqualToString:@"collectlogs"]) return [self opCollectLogs:request];
            if ([op isEqualToString:@"logtail"]) return [self opLogTail:request];
            if ([op isEqualToString:@"list"]) return [self opList:request];
            if ([op isEqualToString:@"install"]) return [self opInstall:request];
            if ([op isEqualToString:@"remove"]) return [self opRemove:request];
            if ([op isEqualToString:@"reset"]) return [self opReset:request];
            if ([op isEqualToString:@"respring"]) return [self opRespring];
            return @{ @"ok": @NO, @"error": [NSString stringWithFormat:@"Unknown op: %@", op] };
        } @catch (NSException *exception) {
            return @{ @"ok": @NO, @"error": [NSString stringWithFormat:@"Internal error: %@", exception.reason ?: exception.name] };
        }
    }
}

@end

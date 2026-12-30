#import "TMStore.h"
#import "TMUtil.h"
#import "TMZip.h"
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <sys/utsname.h>
#import <unistd.h>
#import <time.h>
#import <math.h>

NSString *const TMDaemonVersion = @"1.4.10";
NSString *const TMSocketPath = @"/var/jb/var/run/tendiesd.sock";

static NSString *const kDataDir = @"/var/mobile/Library/TendiesManager";
static NSString *const kExtensionsRel = @"Library/Application Support/PRBPosterExtensionDataStore/61/Extensions";
static NSString *const kContainersDir = @"/var/mobile/Containers/Data/Application";
static NSString *const kPBIdentifier = @"com.apple.PosterBoard";
static const NSInteger kCurrentManifestSchema = 8;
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

static const unsigned long long kMaxTendiesFileBytes = 1024ULL * 1024ULL * 1024ULL;

#pragma mark - Small helpers

static BOOL TMIsDirectory(NSString *path) {
    BOOL isDir = NO;
    return [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir] && isDir;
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
        NSArray<NSString *> *afterPaths = [fm subpathsAtPath:folder] ?: @[];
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

/// Repairs a managed Collections descriptor into the shape PosterBoard expects
/// on iOS 18: string userInfo id, no template suggestion metadata / snapshots /
/// foreign-device supplements, versions/1, classic LayeredAnimation content
/// version, or a full legacy conversion of iOS 26 Marble/Lavender templates.
- (BOOL)normalizeCollectionsDescriptorAtPath:(NSString *)folder
                                 displayName:(NSString *)displayName
                         fallbackScreenClass:(NSString *)fallbackScreenClass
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
                BOOL canonicalRepair = convertedModern || repairedFloating;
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
                    if (canonicalRepair) {
                        BOOL stateChanged = NO;
                        if (!TMEnsureStandardStatesInMainCAMLPreservingOwnership([caDir stringByAppendingPathComponent:@"main.caml"], &stateChanged)) {
                            if (error) *error = TMError(7009, @"Could not repair %@/main.caml states", child);
                            return NO;
                        }
                        if (stateChanged) didChange = YES;
                    }
                }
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
/// metadata. Any failure leaves the schema at the last completed stage so the
/// next request retries.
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
    if (schema < 8) {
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
            if (![self saveManifest:updatedManifest version:7]) {
                NSLog(@"[tendiesd] could not save intermediate schema 7 manifest");
            }
            NSLog(@"[tendiesd] Collections normalization incomplete; keeping manifest schema at 7 for retry (normalized=%lu)",
                  (unsigned long)normalized);
            if (posterBoardDirty) [self reloadPosterBoardForContainer:container];
            return;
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
    if (![fm createDirectoryAtPath:destination withIntermediateDirectories:YES attributes:nil error:error]) {
        return NO;
    }
    chmod(destination.fileSystemRepresentation, 0755);
    chown(destination.fileSystemRepresentation, uid, gid);

    NSDirectoryEnumerator<NSString *> *enumerator = [fm enumeratorAtPath:source];
    for (NSString *rel in enumerator) {
        NSString *src = [source stringByAppendingPathComponent:rel];
        NSString *dst = [destination stringByAppendingPathComponent:rel];
        NSDictionary *attrs = [fm attributesOfItemAtPath:src error:nil];
        NSString *type = attrs[NSFileType];
        if ([type isEqualToString:NSFileTypeSymbolicLink]) {
            [enumerator skipDescendants];
            continue;
        }
        if ([type isEqualToString:NSFileTypeDirectory]) {
            if (![fm createDirectoryAtPath:dst withIntermediateDirectories:YES attributes:nil error:error]) return NO;
            chmod(dst.fileSystemRepresentation, 0755);
            chown(dst.fileSystemRepresentation, uid, gid);
        } else if ([type isEqualToString:NSFileTypeRegular]) {
            NSString *parent = dst.stringByDeletingLastPathComponent;
            if (![fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:error]) return NO;
            if ([fm fileExistsAtPath:dst]) [fm removeItemAtPath:dst error:nil];
            if (![fm copyItemAtPath:src toPath:dst error:error]) return NO;
            NSNumber *posix = attrs[NSFilePosixPermissions];
            mode_t mode = (posix.unsignedIntValue & 0111) ? 0755 : 0644;
            chmod(dst.fileSystemRepresentation, mode);
            chown(dst.fileSystemRepresentation, uid, gid);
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
    NSLog(@"[tendiesd] PosterBoard prefs refreshed; killed %d PosterBoard process(es); cleared %lu GalleryCache item(s)",
          killed, (unsigned long)cleared);
    return killed;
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
    NSString *extRoot = container ? [self extensionsRootForContainer:container] : nil;
    if (container) {
        resp[@"extensionsRoot"] = extRoot;
        resp[@"extensionsRootExists"] = @(TMIsDirectory(extRoot));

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
                if (TMIsDirectory(path)) liveManagedEntries++;
            }
        }
        resp[@"prefsContainer"] = TMPreferenceSummary(
            [[container stringByAppendingPathComponent:@"Library/Preferences"]
             stringByAppendingPathComponent:@"com.apple.PosterBoard.unprotectedUserDefaults.plist"]);
    }
    resp[@"prefsGlobal"] = TMPreferenceSummary(
        @"/var/mobile/Library/Preferences/com.apple.PosterBoard.unprotectedUserDefaults.plist");
    resp[@"manifestPacks"] = @(manifest.count);
    resp[@"manifestEntries"] = @(manifestEntries);
    resp[@"liveManagedEntries"] = @(liveManagedEntries);
    resp[@"missingManagedEntries"] = @(manifestEntries - MIN(manifestEntries, liveManagedEntries));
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

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:@"=== Tendies Manager log bundle ==="];
    [lines addObject:[@"generated: " stringByAppendingString:generated]];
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
    [lines addObject:@"--- Datastore ---"];
    [lines addObject:container ? [self datastoreSummaryForContainer:container] : @"(no container)"];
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
            shown++;
        }
        if (shown == 0) [lines addObject:[NSString stringWithFormat:@"  %@: (no descriptor folders)", ext]];
    }
    [lines addObject:@""];
    [lines addObject:@"--- tendiesd.log tail (max 192 KiB) ---"];
    [lines addObject:TMTailFile(@"/var/jb/var/log/tendiesd.log", (NSUInteger)(192 * 1024))];

    NSString *text = [lines componentsJoinedByString:@"\n"];
    return @{ @"ok": @YES, @"text": text, @"generated": generated, @"version": TMDaemonVersion };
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
    if (!TMZipExtract(path, staging, &err)) {
        cleanup();
        return @{ @"ok": @NO, @"error": [@"Could not unpack .tendies: " stringByAppendingString:TMExtractErrorMessage(err)] };
    }

    NSArray<NSDictionary *> *descriptors = [self findDescriptorsInRoot:staging error:&err];
    if (!descriptors) {
        cleanup();
        return @{ @"ok": @NO, @"error": TMExtractErrorMessage(err) };
    }

    uid_t uid; gid_t gid;
    TMGetOwner(container, &uid, &gid);

    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    NSMutableArray<NSString *> *warnings = [NSMutableArray array];
    NSMutableArray<NSString *> *failures = [NSMutableArray array];
    NSMutableSet<NSString *> *seenFolders = [NSMutableSet set];
    NSMutableSet<NSString *> *usedIDs = [self collectDescriptorIdentifiersInExtensionsRoot:extRoot];
    NSString *screenClass = [self resolvedScreenClassForRequest:request updateCache:YES];
    NSString *deviceModel = [self resolvedDeviceModelForRequest:request updateCache:NO];
    if (!TMIsValidScreenClass(screenClass)) {
        screenClass = nil;
        [warnings addObject:@"Screen class could not be determined; wallpaper was kept in its original screen class."];
        NSLog(@"[tendiesd] install without screen class: model=%@", deviceModel ?: @"?");
    }

    for (NSDictionary *desc in descriptors) {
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
            if ([self copyTree:sourceFolder to:dest uid:uid gid:gid error:&copyErr]) {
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

    int killed = [self reloadPosterBoardForContainer:container];
    NSLog(@"[tendiesd] install complete name=%@ source=%@ descriptors=%lu entries=%lu killedPosterBoard=%d",
          displayName, path.lastPathComponent, (unsigned long)seenFolders.count, (unsigned long)entries.count, killed);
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

- (NSDictionary *)opList {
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
                size += TMDirectorySize(path);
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
                @"size": @(TMDirectorySize(path)),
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
            if ([op isEqualToString:@"list"]) return [self opList];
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

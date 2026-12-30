#import "TMStore.h"
#import "TMUtil.h"
#import "TMZip.h"
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <sys/utsname.h>
#import <unistd.h>
#import <time.h>

NSString *const TMDaemonVersion = @"1.4.6";
NSString *const TMSocketPath = @"/var/jb/var/run/tendiesd.sock";

static NSString *const kDataDir = @"/var/mobile/Library/TendiesManager";
static NSString *const kExtensionsRel = @"Library/Application Support/PRBPosterExtensionDataStore/61/Extensions";
static NSString *const kContainersDir = @"/var/mobile/Containers/Data/Application";
static NSString *const kPBIdentifier = @"com.apple.PosterBoard";
static const NSInteger kCurrentManifestSchema = 4;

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

#pragma mark - Store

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
    NSDictionary *root = @{ @"version": @(kCurrentManifestSchema), @"items": items };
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
    if ([lowerPath rangeOfString:@"mercury"].location != NSNotFound) return kExtMercury;
    if ([lowerPath rangeOfString:@"video"].location != NSNotFound ||
        [lowerPath rangeOfString:@"photo"].location != NSNotFound) return kExtPhotos;
    if ([lowerPath rangeOfString:@"collection"].location != NSNotFound ||
        [lowerPath rangeOfString:@"wallpaperkit"].location != NSNotFound) return kExtCollections;
    if ([lowerPath rangeOfString:@"kaleidoscope"].location != NSNotFound) {
        return @"com.apple.Posters.KaleidoscopePosterApp.KaleidoscopePoster";
    }
    if ([lowerPath rangeOfString:@"unity"].location != NSNotFound) {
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
/// userInfo's wallpaperRepresentingIdentifier (integer), and Wallpaper.plist's
/// top-level identifier (integer). suggestionMetadata, gallery UUIDs, asset
/// filenames, content directories, and nested asset identifiers stay untouched
/// so PosterBoard's provider can still resolve the descriptor and its assets.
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
            if (dict[@"wallpaperRepresentingIdentifier"] == nil) continue;
            dict[@"wallpaperRepresentingIdentifier"] = numericID;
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

/// Schema v1-v3 installs may carry stale/rewritten suggestion metadata, reused
/// CAPlayground IDs, or renamed asset directories. Re-key every managed
/// descriptor folder once with the Pocket Poster rewrite and leave
/// suggestionMetadata/filenames alone, then mark schema 4. If any write fails
/// the manifest version stays put so the next request retries.
- (void)migrateLegacyInstallsIfNeeded {
    if ([self manifestSchemaVersion] >= kCurrentManifestSchema) return;
    NSError *err = nil;
    NSString *container = [self posterBoardContainer:&err];
    if (!container) return;
    NSString *extRoot = [self extensionsRootForContainer:container];
    if (!TMIsDirectory(extRoot)) return;

    NSMutableArray *manifest = [self loadManifest];
    NSMutableSet<NSString *> *usedIDs = [self collectDescriptorIdentifiersInExtensionsRoot:extRoot];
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
        NSLog(@"[tendiesd] migration incomplete; keeping manifest schema at %ld for retry",
              (long)[self manifestSchemaVersion]);
        return;
    }
    if (![self saveManifest:manifest]) {
        NSLog(@"[tendiesd] migration could not save manifest");
        return;
    }
    if (rewritten > 0) {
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

- (int)reloadPosterBoardForContainer:(NSString *)container {
    [self updatePosterBoardPreferencesForContainer:container];
    int killed = TMKillProcessesNamed(@"PosterBoard");
    NSLog(@"[tendiesd] PosterBoard prefs refreshed; killed %d PosterBoard process(es)", killed);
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
    NSMutableDictionary *resp = [@{
        @"ok": @YES,
        @"version": TMDaemonVersion,
        @"manifestSchema": @([self manifestSchemaVersion]),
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

static NSString *TMTrimmedRequestString(NSDictionary *request, NSString *key) {
    id value = request[key];
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *s = [(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (s.length > 240) s = [s substringToIndex:240];
    return s;
}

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
    id userInfo = TMReadPlist([path stringByAppendingPathComponent:kMarkerUserInfo]);
    NSString *userInfoID = [userInfo isKindOfClass:NSDictionary.class]
        ? TMDescribePlistValue(((NSDictionary *)userInfo)[@"wallpaperRepresentingIdentifier"]) : @"(missing)";

    NSMutableArray<NSString *> *wallpaperIDs = [NSMutableArray array];
    NSMutableArray<NSString *> *contentNames = [NSMutableArray array];
    NSMutableArray<NSString *> *suggestionStrings = [NSMutableArray array];
    NSDirectoryEnumerator<NSString *> *enumerator = [fm enumeratorAtPath:path];
    NSUInteger seen = 0;
    for (NSString *rel in enumerator) {
        if (++seen > 4000) break;
        if (![rel.lastPathComponent isEqualToString:kMarkerWallpaper]) continue;
        id plist = TMReadPlist([path stringByAppendingPathComponent:rel]);
        if (![plist isKindOfClass:NSDictionary.class]) continue;
        id ident = ((NSDictionary *)plist)[@"identifier"];
        if (ident) [wallpaperIDs addObject:[NSString stringWithFormat:@"%@=%@", rel.lastPathComponent, TMDescribePlistValue(ident)]];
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
        NSArray<NSString *> *names = [[fm contentsOfDirectoryAtPath:contentsDir error:nil]
                                      sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *name in names) {
            if ([name isEqualToString:@".DS_Store"]) continue;
            [contentNames addObject:[NSString stringWithFormat:@"v%@/%@", version, name]];
        }
    }

    return [NSString stringWithFormat:@"id=%@ userInfo=%@ wallpaper=[%@] suggestion=[%@] contents=[%@] size=%llu",
            markerID.length ? markerID : @"(missing)",
            userInfoID,
            TMShortList(wallpaperIDs, 6, 220),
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

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:@"=== Tendies Manager log bundle ==="];
    [lines addObject:[@"generated: " stringByAppendingString:generated]];
    [lines addObject:[NSString stringWithFormat:@"app: %@ (%@) iOS=%@ device=%@ screen=%@", appVersion, appBuild, appIOS, appDevice, appScreen]];
    [lines addObject:[NSString stringWithFormat:@"daemon: %@ device: %@", TMDaemonVersion, TMDeviceSummary()]];
    [lines addObject:@""];
    [lines addObject:@"--- Diagnostics ---"];
    [lines addObject:[NSString stringWithFormat:@"daemon version: %@", diag[@"version"] ?: @"?"]];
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
    NSDictionary *record = @{
        @"id": recordID,
        @"name": displayName,
        @"source": path.lastPathComponent,
        @"installedAt": @((long long)time(NULL)),
        @"target": primaryTarget,
        @"entries": entries
    };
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

    NSMutableDictionary *resp = [@{
        @"ok": @YES,
        @"record": @{
            @"id": recordID,
            @"name": displayName,
            @"descriptorCount": @(seenFolders.count),
            @"installedCount": @(entries.count),
            @"target": primaryTarget,
            @"installedAt": installedAt
        },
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
    int killed = TMKillProcessesNamed(@"SpringBoard");
    if (killed == 0) {
        return @{ @"ok": @NO, @"error": @"SpringBoard process was not found." };
    }
    return @{ @"ok": @YES, @"killed": @(killed) };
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

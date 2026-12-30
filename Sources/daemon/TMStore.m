#import "TMStore.h"
#import "TMUtil.h"
#import "TMZip.h"
#import <sys/stat.h>
#import <unistd.h>
#import <time.h>

NSString *const TMDaemonVersion = @"1.2.2";
NSString *const TMSocketPath = @"/var/jb/var/run/tendiesd.sock";

static NSString *const kDataDir = @"/var/mobile/Library/TendiesManager";
static NSString *const kExtensionsRel = @"Library/Application Support/PRBPosterExtensionDataStore/61/Extensions";
static NSString *const kContainersDir = @"/var/mobile/Containers/Data/Application";
static NSString *const kPBIdentifier = @"com.apple.PosterBoard";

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

- (BOOL)saveManifest:(NSArray *)items {
    NSDictionary *root = @{ @"version": @1, @"items": items };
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

#pragma mark - Plist ID rewriting (mirrors AirCard)

- (void)setPlistKey:(NSString *)key toValue:(id)value inFile:(NSString *)path {
    id plist = TMReadPlist(path);
    if (![plist isKindOfClass:NSDictionary.class]) return;
    NSMutableDictionary *dict = [plist mutableCopy];
    dict[key] = value;
    TMWriteBinaryPlist(dict, path, nil);
}

- (void)rewriteIdentifiersInFolder:(NSString *)folder randomID:(int)rid {
    // Suggestion metadata pairs descriptorIdentifier with wallpaper identifiers.
    // Randomising only one of them breaks PosterKit's suggestion lookup.
    if ([[NSFileManager defaultManager] fileExistsAtPath:[folder stringByAppendingPathComponent:kMarkerSuggestion]]) {
        return;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDirectoryEnumerator<NSString *> *enumerator = [fm enumeratorAtPath:folder];
    for (NSString *rel in enumerator) {
        NSString *full = [folder stringByAppendingPathComponent:rel];
        NSString *name = full.lastPathComponent;
        if ([name isEqualToString:kMarkerDescriptorID]) {
            NSString *content = [NSString stringWithContentsOfFile:full encoding:NSUTF8StringEncoding error:nil];
            if (content && TMPathHasIntegerContent(content)) {
                [[NSString stringWithFormat:@"%d", rid] writeToFile:full atomically:YES encoding:NSUTF8StringEncoding error:nil];
            }
        } else if ([name isEqualToString:kMarkerUserInfo]) {
            id plist = TMReadPlist(full);
            if ([plist isKindOfClass:NSDictionary.class] &&
                ((NSDictionary *)plist)[@"wallpaperRepresentingIdentifier"] != nil) {
                [self setPlistKey:@"wallpaperRepresentingIdentifier" toValue:@(rid) inFile:full];
            }
        } else if ([name hasSuffix:kMarkerWallpaper]) {
            id plist = TMReadPlist(full);
            if ([plist isKindOfClass:NSDictionary.class]) {
                [self setPlistKey:@"identifier" toValue:@(rid) inFile:full];
            }
        }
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

- (void)updatePosterBoardPreferencesForContainer:(NSString *)container {
    NSDictionary *updates = @{
        @"PBF_RESET_FILE_PROTECTIONS": @YES,
        @"PBF_LOCALE_DID_CHANGE": @YES,
        @"PersistedPosterContainerBundleIdentifiers": @[
            kExtCollectionsModern, kExtCollections, kExtMercury, kExtMercuryModern, kExtPhotos
        ],
        @"CompletedPosterBundleIdentifierMigrations": @[
            @"com.apple.Posters.UnityPosterApp.ExtragalacticPoster",
            @"com.apple.Posters.WeatherPosterApp.WeatherPoster",
            @"com.apple.Posters.UnityPosterApp.Unity2025Poster",
            @"com.apple.Posters.UnityPosterApp.UnityPosterExtension",
            @"com.apple.Posters.UnityPosterApp.RhizomePoster",
            @"com.apple.Posters.KaleidoscopePosterApp.KaleidoscopePoster"
        ]
    };
    NSArray<NSString *> *targets = @[
        [[container stringByAppendingPathComponent:@"Library/Preferences"]
            stringByAppendingPathComponent:@"com.apple.PosterBoard.unprotectedUserDefaults.plist"],
        @"/var/mobile/Library/Preferences/com.apple.PosterBoard.unprotectedUserDefaults.plist"
    ];
    uid_t uid; gid_t gid;
    TMGetOwner(@"/var/mobile", &uid, &gid);
    for (NSString *path in targets) {
        id existing = TMReadPlist(path);
        NSMutableDictionary *dict = [existing isKindOfClass:NSDictionary.class] ? [existing mutableCopy] : [NSMutableDictionary dictionary];
        [dict addEntriesFromDictionary:updates];
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        if (TMWriteBinaryPlist(dict, path, nil)) {
            chown(path.fileSystemRepresentation, uid, gid);
            chmod(path.fileSystemRepresentation, 0644);
        }
    }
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

        int rid = (int)(10000 + arc4random_uniform(90000));
        [self rewriteIdentifiersInFolder:sourceFolder randomID:rid];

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

    NSString *installedAt = nil;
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

    [self updatePosterBoardPreferencesForContainer:container];
    int killed = TMKillProcessesNamed(@"PosterBoard");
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
        @"killedPosterBoard": @(killed)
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
        [self updatePosterBoardPreferencesForContainer:container];
        killed = TMKillProcessesNamed(@"PosterBoard");
    }
    NSMutableDictionary *resp = [@{
        @"ok": @YES,
        @"removed": @(removed),
        @"killedPosterBoard": @(killed)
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
    } else if ([scope isEqualToString:@"collections"]) {
        NSMutableArray<NSString *> *exts = [NSMutableArray arrayWithObject:kExtCollections];
        if (TMIsDirectory([extRoot stringByAppendingPathComponent:kExtCollectionsModern])) {
            [exts addObject:kExtCollectionsModern];
        }
        NSSet<NSString *> *extSet = [NSSet setWithArray:exts];
        for (NSString *ext in exts) {
            NSString *descDir = [[extRoot stringByAppendingPathComponent:ext] stringByAppendingPathComponent:@"descriptors"];
            NSArray<NSString *> *children = [fm contentsOfDirectoryAtPath:descDir error:nil];
            for (NSString *child in children) {
                if ([child hasPrefix:@"."]) continue;
                NSString *path = [descDir stringByAppendingPathComponent:child];
                if (!TMPathInside(path, descDir)) continue;
                if ([fm removeItemAtPath:path error:nil]) removed++;
            }
        }
        NSMutableArray *manifest = [self loadManifest];
        NSMutableArray *pruned = [NSMutableArray array];
        for (NSDictionary *record in manifest) {
            NSArray *entries = [record[@"entries"] isKindOfClass:NSArray.class] ? record[@"entries"] : @[];
            NSMutableArray *kept = [NSMutableArray array];
            for (NSDictionary *entry in entries) {
                if (![entry isKindOfClass:NSDictionary.class]) continue;
                NSString *ext = entry[@"extension"];
                if ([extSet containsObject:ext]) continue;
                NSString *folder = entry[@"folder"];
                if (!TMIsSafeExtension(ext) || !TMIsSafeComponent(folder)) continue;
                NSString *descDir = [[extRoot stringByAppendingPathComponent:ext] stringByAppendingPathComponent:@"descriptors"];
                NSString *path = [descDir stringByAppendingPathComponent:folder];
                if (TMIsDirectory(path)) [kept addObject:entry];
            }
            if (kept.count) {
                NSMutableDictionary *updated = [record mutableCopy];
                updated[@"entries"] = kept;
                [pruned addObject:updated];
            }
        }
        [self saveManifest:pruned];
    } else {
        return @{ @"ok": @NO, @"error": @"Unknown reset scope." };
    }

    int killed = 0;
    if (removed > 0) {
        [self updatePosterBoardPreferencesForContainer:container];
        killed = TMKillProcessesNamed(@"PosterBoard");
    }
    return @{ @"ok": @YES, @"removed": @(removed), @"killedPosterBoard": @(killed) };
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
            if ([op isEqualToString:@"status"]) return [self opStatus];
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

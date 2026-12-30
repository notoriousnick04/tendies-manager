#import "TMStore.h"
#import "TMUtil.h"
#import "TMZip.h"
#import <sys/stat.h>
#import <unistd.h>
#import <time.h>

NSString *const TMDaemonVersion = @"1.4.3";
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

- (NSInteger)manifestSchemaVersion {
    NSData *data = [NSData dataWithContentsOfFile:self.manifestPath];
    if (!data) return 2;
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![root isKindOfClass:NSDictionary.class]) return 2;
    id version = ((NSDictionary *)root)[@"version"];
    if (![version isKindOfClass:NSNumber.class]) return 1;
    return [(NSNumber *)version integerValue];
}

- (BOOL)saveManifest:(NSArray *)items {
    NSDictionary *root = @{ @"version": @2, @"items": items };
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

/// Property list decoding surfaces NSKeyedArchiver object references as
/// private NSKeyedArchiverUID instances; read their referenced $objects index
/// without unarchiving (the archived classes are not available to the daemon).
static NSUInteger TMArchiveUIDValue(id value) {
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value unsignedIntegerValue];
    NSString *className = NSStringFromClass([value class]);
    if (![className containsString:@"KeyedArchiverUID"]) return NSNotFound;
    SEL sel = NSSelectorFromString(@"value");
    if (![value respondsToSelector:sel]) return NSNotFound;
    NSMethodSignature *sig = [value methodSignatureForSelector:sel];
    if (!sig || sig.methodReturnLength == 0 || sig.methodReturnLength > sizeof(uint64_t)) return NSNotFound;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    inv.target = value;
    inv.selector = sel;
    [inv invoke];
    uint64_t result = 0;
    [inv getReturnValue:&result];
    return (NSUInteger)result;
}

- (void)collectIdentifierTokensFromObject:(id)obj intoSet:(NSMutableSet<NSString *> *)tokens {
    if ([obj isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = obj;
        for (id key in dict) {
            id value = dict[key];
            if ([key isKindOfClass:NSString.class] && [(NSString *)key isEqualToString:@"identifier"]) {
                NSString *token = TMNumericToken(value);
                if (token) [tokens addObject:token];
            }
            [self collectIdentifierTokensFromObject:value intoSet:tokens];
        }
    } else if ([obj isKindOfClass:NSArray.class]) {
        for (id value in (NSArray *)obj) {
            [self collectIdentifierTokensFromObject:value intoSet:tokens];
        }
    }
}

- (id)remapWallpaperObject:(id)obj
                renameMap:(NSDictionary<NSString *, NSString *> *)renameMap
                    newID:(NSNumber *)newID {
    if ([obj isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = obj;
        NSMutableDictionary *out = [NSMutableDictionary dictionaryWithCapacity:dict.count];
        for (id key in dict) {
            id value = dict[key];
            id mapped = nil;
            if ([key isKindOfClass:NSString.class] && [(NSString *)key isEqualToString:@"identifier"] &&
                TMNumericToken(value) != nil) {
                mapped = newID;
            } else if ([value isKindOfClass:NSString.class] && renameMap[value] != nil) {
                mapped = renameMap[value];
            } else {
                mapped = [self remapWallpaperObject:value renameMap:renameMap newID:newID];
            }
            if (key && mapped) out[key] = mapped;
        }
        return out;
    }
    if ([obj isKindOfClass:NSArray.class]) {
        NSArray *array = obj;
        NSMutableArray *out = [NSMutableArray arrayWithCapacity:array.count];
        for (id value in array) {
            id mapped = [self remapWallpaperObject:value renameMap:renameMap newID:newID];
            if (mapped) [out addObject:mapped];
        }
        return out;
    }
    return obj;
}

- (void)rewriteSuggestionMetadataAtPath:(NSString *)path
                        oldDescriptorID:(NSString *)oldID
                                  newID:(NSString *)newID
                                newUUID:(NSString *)newUUID {
    id plist = TMReadPlist(path);
    if (![plist isKindOfClass:NSDictionary.class]) return;
    NSMutableDictionary *root = [plist mutableCopy];
    id objectsObj = root[@"$objects"];
    if (![objectsObj isKindOfClass:NSArray.class]) return;
    NSMutableArray *objects = [objectsObj mutableCopy];

    NSString *oldPrefix = [oldID stringByAppendingString:@"."];
    BOOL resolvedDescriptor = NO;
    for (NSUInteger i = 0; i < objects.count; i++) {
        id obj = objects[i];
        if (![obj isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *dict = obj;
        if (dict[@"descriptorIdentifier"] == nil) continue;
        NSMutableDictionary *updated = [dict mutableCopy];

        id descRef = dict[@"descriptorIdentifier"];
        NSUInteger descIdx = TMArchiveUIDValue(descRef);
        if (descIdx != NSNotFound && descIdx < objects.count && [objects[descIdx] isKindOfClass:NSString.class]) {
            NSString *s = objects[descIdx];
            if ([s isEqualToString:oldID]) {
                objects[descIdx] = newID;
                resolvedDescriptor = YES;
            } else if ([s hasPrefix:oldPrefix]) {
                objects[descIdx] = [newID stringByAppendingString:[s substringFromIndex:oldID.length]];
                resolvedDescriptor = YES;
            }
        } else if ([descRef isKindOfClass:NSString.class]) {
            NSString *s = descRef;
            if ([s isEqualToString:oldID]) {
                updated[@"descriptorIdentifier"] = newID;
                resolvedDescriptor = YES;
            } else if ([s hasPrefix:oldPrefix]) {
                updated[@"descriptorIdentifier"] = [newID stringByAppendingString:[s substringFromIndex:oldID.length]];
                resolvedDescriptor = YES;
            }
        }

        id identRef = dict[@"identifier"];
        if (identRef != nil) {
            NSUInteger identIdx = TMArchiveUIDValue(identRef);
            if (identIdx != NSNotFound && identIdx < objects.count && [objects[identIdx] isKindOfClass:NSString.class]) {
                objects[identIdx] = newUUID;
            } else if ([identRef isKindOfClass:NSString.class]) {
                updated[@"identifier"] = newUUID;
            }
        }
        objects[i] = updated;
    }

    if (!resolvedDescriptor) {
        for (NSUInteger i = 0; i < objects.count; i++) {
            if (![objects[i] isKindOfClass:NSString.class]) continue;
            NSString *s = objects[i];
            if ([s isEqualToString:oldID]) {
                objects[i] = newID;
            } else if ([s hasPrefix:oldPrefix]) {
                objects[i] = [newID stringByAppendingString:[s substringFromIndex:oldID.length]];
            }
        }
    }

    root[@"$objects"] = objects;
    TMWriteBinaryPlist(root, path, nil);
}

/// Rewrites every place a CAPlayground/PosterKit pack stores its numeric
/// identity: descriptor identifier, suggestion metadata (including the
/// gallery item UUID), userInfo string/filename, Wallpaper.plist identifiers
/// and referenced .ca filenames, plus the prefixed .wallpaper/.ca directories.
/// Leaves the pack internally consistent and unique per installed copy.
- (BOOL)rewriteIdentifiersInFolder:(NSString *)folder randomID:(int)rid newUUID:(NSString *)newUUID {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *descPath = [folder stringByAppendingPathComponent:kMarkerDescriptorID];
    NSString *descRaw = [NSString stringWithContentsOfFile:descPath encoding:NSUTF8StringEncoding error:nil];
    if (!descRaw) return YES; // Nothing to rewrite; keep non-numeric identifier packs installable.
    NSString *oldID = [descRaw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!TMPathHasIntegerContent(oldID)) return YES;

    NSString *newID = [NSString stringWithFormat:@"%d", rid];
    NSNumber *newIDNumber = @(rid);
    NSMutableSet<NSString *> *tokens = [NSMutableSet setWithObject:oldID];
    NSMutableArray<NSString *> *allDirs = [NSMutableArray array];

    NSDirectoryEnumerator<NSString *> *enumerator = [fm enumeratorAtPath:folder];
    for (NSString *rel in enumerator) {
        NSString *full = [folder stringByAppendingPathComponent:rel];
        NSString *name = full.lastPathComponent;
        BOOL isDir = TMIsDirectory(full);
        if (isDir) {
            [allDirs addObject:rel];
            if ([name hasSuffix:@".wallpaper"] || [name hasSuffix:@".ca"]) {
                NSString *base = [name componentsSeparatedByString:@"."].firstObject;
                if (TMPathHasIntegerContent(base)) [tokens addObject:base];
            }
            continue;
        }
        if ([name isEqualToString:kMarkerWallpaper]) {
            id plist = TMReadPlist(full);
            if ([plist isKindOfClass:NSDictionary.class]) {
                NSDictionary *dict = plist;
                NSString *top = TMNumericToken(dict[@"identifier"]);
                if (top) [tokens addObject:top];
                [self collectIdentifierTokensFromObject:dict[@"assets"] intoSet:tokens];
            }
        } else if ([name isEqualToString:kMarkerUserInfo]) {
            id plist = TMReadPlist(full);
            if ([plist isKindOfClass:NSDictionary.class]) {
                NSString *token = TMNumericToken(((NSDictionary *)plist)[@"wallpaperRepresentingIdentifier"]);
                if (token) [tokens addObject:token];
            }
        }
    }

    NSMutableArray<NSString *> *renameRels = [NSMutableArray array];
    for (NSString *rel in allDirs) {
        NSString *name = rel.lastPathComponent;
        for (NSString *token in tokens) {
            if ([name hasPrefix:[token stringByAppendingString:@"."]]) {
                [renameRels addObject:rel];
                break;
            }
        }
    }
    [renameRels sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        if (a.length != b.length) return a.length > b.length ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];
    }];

    NSMutableDictionary<NSString *, NSString *> *renameMap = [NSMutableDictionary dictionary];
    for (NSString *rel in renameRels) {
        NSString *oldFull = [folder stringByAppendingPathComponent:rel];
        NSString *name = oldFull.lastPathComponent;
        NSString *matched = nil;
        for (NSString *token in tokens) {
            if ([name hasPrefix:[token stringByAppendingString:@"."]] &&
                (matched == nil || token.length > matched.length)) {
                matched = token;
            }
        }
        if (!matched) continue;
        NSString *newName = [newID stringByAppendingString:[name substringFromIndex:matched.length]];
        NSString *parentRel = rel.stringByDeletingLastPathComponent;
        NSString *dst = parentRel.length
            ? [[folder stringByAppendingPathComponent:parentRel] stringByAppendingPathComponent:newName]
            : [folder stringByAppendingPathComponent:newName];
        if ([oldFull isEqualToString:dst]) continue;
        if ([fm fileExistsAtPath:dst]) {
            NSLog(@"[tendiesd] identifier rewrite collision at %@", dst);
            return NO;
        }
        NSError *moveErr = nil;
        if (![fm moveItemAtPath:oldFull toPath:dst error:&moveErr]) {
            NSLog(@"[tendiesd] identifier rewrite rename failed %@ -> %@: %@", oldFull, dst, moveErr);
            return NO;
        }
        renameMap[name] = newName;
    }

    NSMutableArray<NSString *> *wallpaperPlists = [NSMutableArray array];
    NSMutableArray<NSString *> *userInfos = [NSMutableArray array];
    NSDirectoryEnumerator<NSString *> *postEnum = [fm enumeratorAtPath:folder];
    for (NSString *rel in postEnum) {
        NSString *name = rel.lastPathComponent;
        NSString *full = [folder stringByAppendingPathComponent:rel];
        if (TMIsDirectory(full)) continue;
        if ([name isEqualToString:kMarkerWallpaper]) [wallpaperPlists addObject:full];
        else if ([name isEqualToString:kMarkerUserInfo]) [userInfos addObject:full];
    }

    for (NSString *path in wallpaperPlists) {
        id plist = TMReadPlist(path);
        if (![plist isKindOfClass:NSDictionary.class]) continue;
        id remapped = [self remapWallpaperObject:plist renameMap:renameMap newID:newIDNumber];
        TMWriteBinaryPlist(remapped, path, nil);
    }
    for (NSString *path in userInfos) {
        id plist = TMReadPlist(path);
        if (![plist isKindOfClass:NSDictionary.class]) continue;
        NSMutableDictionary *dict = [plist mutableCopy];
        if (dict[@"wallpaperRepresentingIdentifier"] != nil) {
            dict[@"wallpaperRepresentingIdentifier"] = newID;
        }
        id oldFile = dict[@"wallpaperRepresentingFileName"];
        if ([oldFile isKindOfClass:NSString.class] && renameMap[oldFile] != nil) {
            dict[@"wallpaperRepresentingFileName"] = renameMap[oldFile];
        }
        TMWriteBinaryPlist(dict, path, nil);
    }

    if (![newID writeToFile:descPath atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
        return NO;
    }

    NSString *suggestionPath = [folder stringByAppendingPathComponent:kMarkerSuggestion];
    if ([fm fileExistsAtPath:suggestionPath]) {
        [self rewriteSuggestionMetadataAtPath:suggestionPath
                              oldDescriptorID:oldID
                                        newID:newID
                                      newUUID:newUUID];
    }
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

#pragma mark - Legacy manifest migration

/// Manifest schema v1 installs could share descriptor IDs and suggestion
/// UUIDs across packs, which makes Collections register them as duplicates.
/// Rewrites each descriptor copy once per folder group so old and new
/// installs coexist; leaves the manifest at v1 if PosterBoard is unreachable
/// so the next request retries.
- (void)migrateLegacyInstallsIfNeeded {
    if ([self manifestSchemaVersion] >= 2) return;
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
            [paths addObject:path];
        }
    }

    NSUInteger rewritten = 0;
    for (NSString *folder in [groups.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        int rid = 0;
        NSString *ridString = nil;
        do {
            rid = (int)(10000 + arc4random_uniform(90000));
            ridString = [NSString stringWithFormat:@"%d", rid];
        } while ([usedIDs containsObject:ridString]);
        [usedIDs addObject:ridString];
        NSString *newUUID = TMNewUUID();

        for (NSString *path in groups[folder]) {
            if ([self rewriteIdentifiersInFolder:path randomID:rid newUUID:newUUID]) {
                rewritten++;
            } else {
                NSLog(@"[tendiesd] migration rewrite failed for %@", path);
            }
        }
    }

    if (![self saveManifest:manifest]) {
        NSLog(@"[tendiesd] migration could not save manifest");
        return;
    }
    if (rewritten > 0) {
        [self updatePosterBoardPreferencesForContainer:container];
        TMKillProcessesNamed(@"PosterBoard");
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

        int rid = 0;
        NSString *ridString = nil;
        do {
            rid = (int)(10000 + arc4random_uniform(90000));
            ridString = [NSString stringWithFormat:@"%d", rid];
        } while ([usedIDs containsObject:ridString]);
        [usedIDs addObject:ridString];

        if (![self rewriteIdentifiersInFolder:sourceFolder randomID:rid newUUID:TMNewUUID()]) {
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
            [self migrateLegacyInstallsIfNeeded];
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

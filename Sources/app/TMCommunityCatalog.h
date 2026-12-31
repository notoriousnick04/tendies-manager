#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// One entry from a registered community wallpaper catalog source.
@interface TMCommunityWallpaper : NSObject
@property (nonatomic, copy) NSString *wallpaperID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *creator;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic, copy) NSString *source;
@property (nonatomic, copy) NSString *sourceKey;
@property (nonatomic, copy) NSString *sourceName;
@property (nonatomic, assign) NSTimeInterval date;
@property (nonatomic, strong) NSURL *fileURL;
@property (nonatomic, strong) NSURL *previewURL;
@end

@interface TMCommunityCatalog : NSObject

+ (instancetype)sharedCatalog;

/// Registered catalog sources as dictionaries with @"key" and @"name".
@property (nonatomic, copy, readonly) NSArray<NSDictionary<NSString *, NSString *> *> *sources;

/// Last successfully fetched catalog, parsed from the per-source disk caches.
/// Empty when nothing has been cached yet. Lets the grid paint instantly on
/// launch before the network fetch finishes.
- (NSArray<TMCommunityWallpaper *> *)cachedWallpapers;

/// Fetches every registered catalog source. A successful source is cached and
/// contributes its items even when another source fails; the call fails only
/// when every source fails. Completion runs on the main queue.
- (void)fetchWithCompletion:(void (^)(NSArray<TMCommunityWallpaper *> *_Nullable items,
                                      NSError *_Nullable error))completion;

/// Downloads a .tendies file to destinationURL, replacing any existing file.
- (void)downloadWallpaper:(TMCommunityWallpaper *)wallpaper
                       to:(NSURL *)destinationURL
               completion:(void (^)(NSError *_Nullable error))completion;

/// Same download with byte progress on the main queue. expectedBytes is -1
/// until the server reports Content-Length.
- (void)downloadWallpaper:(TMCommunityWallpaper *)wallpaper
                       to:(NSURL *)destinationURL
                 progress:(void (^ _Nullable)(long long writtenBytes, long long expectedBytes))progress
               completion:(void (^)(NSError *_Nullable error))completion;

@end

NS_ASSUME_NONNULL_END

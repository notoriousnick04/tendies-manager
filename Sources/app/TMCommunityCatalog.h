#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// One entry from the CAPlayground community wallpaper catalog.
@interface TMCommunityWallpaper : NSObject
@property (nonatomic, copy) NSString *wallpaperID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *creator;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic, copy) NSString *source;
@property (nonatomic, assign) NSTimeInterval date;
@property (nonatomic, strong) NSURL *fileURL;
@property (nonatomic, strong) NSURL *previewURL;
@end

@interface TMCommunityCatalog : NSObject

+ (instancetype)sharedCatalog;

/// Last successfully fetched catalog, parsed from disk. Empty when nothing has
/// been cached yet. Lets the grid paint instantly on launch before the network
/// fetch finishes.
- (NSArray<TMCommunityWallpaper *> *)cachedWallpapers;

/// Fetches wallpapers.json from the CAPlayground/wallpapers GitHub repository
/// (the same catalog that backs caplayground.vercel.app/wallpapers). On success
/// the raw JSON is also written to the caches directory for the next launch.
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

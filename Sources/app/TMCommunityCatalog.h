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

/// Fetches wallpapers.json from the CAPlayground/wallpapers GitHub repository
/// (the same catalog that backs caplayground.vercel.app/wallpapers).
- (void)fetchWithCompletion:(void (^)(NSArray<TMCommunityWallpaper *> *_Nullable items,
                                      NSError *_Nullable error))completion;

/// Downloads a .tendies file to destinationURL, replacing any existing file.
- (void)downloadWallpaper:(TMCommunityWallpaper *)wallpaper
                       to:(NSURL *)destinationURL
               completion:(void (^)(NSError *_Nullable error))completion;

@end

NS_ASSUME_NONNULL_END

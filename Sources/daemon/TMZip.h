#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Extracts a ZIP archive into destDir. Rejects path traversal, symlinks,
/// oversized archives and unsupported entries. Returns NO with an error on
/// malformed or hostile input; destDir may contain partial output on failure.
BOOL TMZipExtract(NSString *zipPath, NSString *destDir, NSError * _Nullable * _Nullable error);

/// Repacks every regular file under sourceDir into a fresh ZIP at zipPath.
/// Entry names are source-relative and sorted; symlinks, traversal names,
/// oversized archives and empty trees are rejected. The archive is written to
/// a temporary sibling and renamed into place.
BOOL TMZipCreate(NSString *sourceDir, NSString *zipPath, NSError * _Nullable * _Nullable error);

NS_ASSUME_NONNULL_END

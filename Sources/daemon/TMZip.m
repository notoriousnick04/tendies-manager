#import "TMZip.h"
#import "TMUtil.h"
#import "vendor/miniz.h"
#import <sys/stat.h>

static const mz_uint kMaxZipEntries = 8192;
static const unsigned long long kMaxZipUncompressedBytes = 512ULL * 1024ULL * 1024ULL;
static const mz_uint kMaxNameBytes = 3072;

@implementation NSString (TMZipPath)
- (BOOL)tm_isLexicallyInside:(NSString *)root {
    NSString *standard = self.stringByStandardizingPath;
    if ([standard isEqualToString:root]) return YES;
    return [standard hasPrefix:[root stringByAppendingString:@"/"]];
}
@end

BOOL TMZipExtract(NSString *zipPath, NSString *destDir, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *localError = nil;
    BOOL ok = YES;

    NSString *root = destDir.stringByStandardizingPath;
    if (![fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:&localError]) {
        if (error) *error = localError;
        return NO;
    }

    mz_zip_archive zip;
    memset(&zip, 0, sizeof(zip));
    if (!mz_zip_reader_init_file(&zip, zipPath.fileSystemRepresentation, 0)) {
        if (error) *error = TMError(1001, @"Not a valid ZIP archive.");
        return NO;
    }

    mz_uint count = mz_zip_reader_get_num_files(&zip);
    if (count > kMaxZipEntries) {
        ok = NO;
        localError = TMError(1002, @"Archive has too many entries (%u).", count);
    }

    unsigned long long totalBytes = 0;
    for (mz_uint i = 0; ok && i < count; i++) {
        mz_zip_archive_file_stat st;
        if (!mz_zip_reader_file_stat(&zip, i, &st)) {
            ok = NO;
            localError = TMError(1003, @"Unreadable archive entry.");
            break;
        }
        mz_uint needed = mz_zip_reader_get_filename(&zip, i, NULL, 0);
        if (needed == 0 || needed > kMaxNameBytes) {
            ok = NO;
            localError = TMError(1004, @"Archive entry name is too long.");
            break;
        }
        char nameBuf[kMaxNameBytes];
        if (mz_zip_reader_get_filename(&zip, i, nameBuf, sizeof(nameBuf)) == 0) {
            ok = NO;
            localError = TMError(1003, @"Unreadable archive entry name.");
            break;
        }
        NSString *entryName = [NSString stringWithUTF8String:nameBuf];
        if (!entryName) {
            ok = NO;
            localError = TMError(1005, @"Archive entry name is not valid UTF-8.");
            break;
        }

        // Normalise separators, then reject absolute paths and traversal.
        entryName = [entryName stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
        if ([entryName hasPrefix:@"/"] || [entryName hasPrefix:@"~"]) {
            ok = NO;
            localError = TMError(1006, @"Archive contains an absolute path.");
            break;
        }
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        for (NSString *part in [entryName componentsSeparatedByString:@"/"]) {
            if (part.length == 0 || [part isEqualToString:@"."]) continue;
            if ([part isEqualToString:@".."]) {
                ok = NO;
                localError = TMError(1006, @"Archive contains a path traversal entry.");
                break;
            }
            [parts addObject:part];
        }
        if (!ok) break;
        if (parts.count == 0) continue;
        if ([parts.firstObject isEqualToString:@"__MACOSX"]) continue;
        if ([parts.lastObject isEqualToString:@".DS_Store"]) continue;

        mode_t unixMode = (mode_t)((st.m_external_attr >> 16) & 0xFFFF);
        if (unixMode != 0 && S_ISLNK(unixMode)) {
            // Symlinks have no place inside a wallpaper descriptor.
            continue;
        }

        totalBytes += st.m_uncomp_size;
        if (totalBytes > kMaxZipUncompressedBytes) {
            ok = NO;
            localError = TMError(1007, @"Archive expands beyond the 512 MB limit.");
            break;
        }

        NSString *relPath = [parts componentsJoinedByString:@"/"];
        NSString *destPath = [root stringByAppendingPathComponent:relPath];
        if (![destPath tm_isLexicallyInside:root]) {
            ok = NO;
            localError = TMError(1006, @"Archive entry escapes the extraction directory.");
            break;
        }

        BOOL isDir = st.m_is_directory || [entryName hasSuffix:@"/"];
        if (isDir) {
            if (![fm createDirectoryAtPath:destPath withIntermediateDirectories:YES attributes:nil error:&localError]) {
                ok = NO;
                break;
            }
            chmod(destPath.fileSystemRepresentation, 0755);
            continue;
        }

        NSString *parent = destPath.stringByDeletingLastPathComponent;
        if (![fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:&localError]) {
            ok = NO;
            break;
        }
        if (st.m_is_encrypted || !st.m_is_supported) {
            ok = NO;
            localError = TMError(1008, @"Archive entry uses an unsupported compression or encryption method.");
            break;
        }
        if (!mz_zip_reader_extract_to_file(&zip, i, destPath.fileSystemRepresentation, 0)) {
            ok = NO;
            localError = TMError(1009, @"Failed to extract an archive entry.");
            break;
        }
        chmod(destPath.fileSystemRepresentation, (unixMode & 0111) ? 0755 : 0644);
    }

    mz_zip_reader_end(&zip);
    if (!ok && error) *error = localError ?: TMError(1009, @"Failed to extract archive.");
    return ok;
}

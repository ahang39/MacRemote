#import "clipboard_files.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

NSPasteboardType const MRClipboardRemoteFileMarkerType = @"dev.macremote.remote-file-promise";
NSPasteboardType const MRClipboardTransientMarkerType = @"org.nspasteboard.TransientType";

static void report_file_access_denied(int errCode)
{
    fprintf(stderr,
            "MacRemote clipboard: local file access denied (errno=%d); allow Files & Folders in System Settings\n",
            errCode);
    [[NSDistributedNotificationCenter defaultCenter]
        postNotificationName:@MR_CLIPBOARD_FILE_ACCESS_DENIED_NOTIFICATION
                      object:nil
                    userInfo:nil
          deliverImmediately:YES];
}

static BOOL is_permission_error(NSError *error)
{
    if (!error)
        return NO;
    if ([error.domain isEqualToString:NSPOSIXErrorDomain])
        return error.code == EPERM || error.code == EACCES;
    if ([error.domain isEqualToString:NSCocoaErrorDomain])
        return error.code == NSFileReadNoPermissionError;
    return NO;
}

/* MS-RDPECLIP FILEDESCRIPTORW wire layout constants. */
static const size_t kFileDescriptorWireSize = 592;
static const size_t kFileNameOffset = 72;
static const size_t kFileNameMaxChars = 260;
static const uint32_t kFdAttributes = 0x00000004U;
static const uint32_t kFdWriteTime = 0x00000020U;
static const uint32_t kFdFileSize = 0x00000040U;
static const uint32_t kFdProgressUI = 0x00004000U;
static const uint32_t kFdUnicode = 0x80000000U;
static const uint32_t kWinAttrDirectory = 0x00000010U;
static const uint32_t kWinAttrNormal = 0x00000080U;
static const uint64_t kWinFileTimeUnixEpochDiff = 11644473600ULL;
static const uint64_t kWinFileTimeTicksPerSec = 10000000ULL;
static const NSUInteger kMaxPathDepth = 64;
static const NSUInteger kMaxComponentUTF8Bytes = 255;

MRClipboardFilePolicy mr_clipboard_file_default_policy(void)
{
    MRClipboardFilePolicy policy;
    policy.maxPullBytes = MR_CLIPBOARD_FILE_MAX_PULL_BYTES;
    policy.maxItems = MR_CLIPBOARD_FILE_MAX_ITEMS;
    policy.chunkBytes = MR_CLIPBOARD_FILE_PULL_CHUNK_BYTES;
    policy.totalTimeoutMs = MR_CLIPBOARD_FILE_PULL_TOTAL_TIMEOUT_MS;
    policy.idleTimeoutMs = MR_CLIPBOARD_FILE_PULL_IDLE_TIMEOUT_MS;
    policy.cacheTTLSeconds = MR_CLIPBOARD_FILE_CACHE_TTL_SECONDS;
    policy.cacheMaxBytes = MR_CLIPBOARD_FILE_CACHE_MAX_BYTES;
    return policy;
}

static uint32_t read_u32_le(const uint8_t *bytes)
{
    return (uint32_t)bytes[0] | ((uint32_t)bytes[1] << 8) |
           ((uint32_t)bytes[2] << 16) | ((uint32_t)bytes[3] << 24);
}

static uint64_t read_u64_le(const uint8_t *bytes)
{
    return (uint64_t)read_u32_le(bytes) | ((uint64_t)read_u32_le(bytes + 4) << 32);
}

static void write_u32_le(uint8_t *bytes, uint32_t value)
{
    bytes[0] = (uint8_t)(value & 0xFFU);
    bytes[1] = (uint8_t)((value >> 8) & 0xFFU);
    bytes[2] = (uint8_t)((value >> 16) & 0xFFU);
    bytes[3] = (uint8_t)((value >> 24) & 0xFFU);
}

static void write_u64_le(uint8_t *bytes, uint64_t value)
{
    write_u32_le(bytes, (uint32_t)(value & 0xFFFFFFFFULL));
    write_u32_le(bytes + 4, (uint32_t)(value >> 32));
}

NSData *mr_clipboard_encode_u64_le(uint64_t value)
{
    uint8_t raw[8];
    write_u64_le(raw, value);
    return [NSData dataWithBytes:raw length:sizeof(raw)];
}

BOOL mr_clipboard_decode_u64_le(const uint8_t *bytes, size_t length, uint64_t *outValue)
{
    if (!bytes || length != 8 || !outValue)
        return NO;
    *outValue = read_u64_le(bytes);
    return YES;
}

NSData *mr_clipboard_encode_drop_effect_copy(void)
{
    static const uint8_t kDropEffectCopy[4] = {1, 0, 0, 0};
    return [NSData dataWithBytes:kDropEffectCopy length:sizeof(kDropEffectCopy)];
}

static uint64_t monotonic_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static NSDate *_Nullable date_from_windows_filetime(uint64_t filetime)
{
    if (filetime == 0)
        return nil;
    uint64_t seconds = filetime / kWinFileTimeTicksPerSec;
    if (seconds < kWinFileTimeUnixEpochDiff)
        return nil;
    uint64_t unixSeconds = seconds - kWinFileTimeUnixEpochDiff;
    uint64_t remTicks = filetime % kWinFileTimeTicksPerSec;
    NSTimeInterval interval = (NSTimeInterval)unixSeconds +
                              ((NSTimeInterval)remTicks / (NSTimeInterval)kWinFileTimeTicksPerSec);
    return [NSDate dateWithTimeIntervalSince1970:interval];
}

static uint64_t windows_filetime_from_date(NSDate *_Nullable date)
{
    if (!date)
        return 0;
    NSTimeInterval unixTime = date.timeIntervalSince1970;
    if (unixTime <= 0)
        return 0;
    uint64_t whole = (uint64_t)unixTime;
    double frac = unixTime - (double)whole;
    if (whole > (UINT64_MAX / kWinFileTimeTicksPerSec) - kWinFileTimeUnixEpochDiff - 1ULL)
        return 0;
    return (whole + kWinFileTimeUnixEpochDiff) * kWinFileTimeTicksPerSec +
           (uint64_t)(frac * (double)kWinFileTimeTicksPerSec);
}

NSString *_Nullable mr_clipboard_sanitize_relative_path(NSString *_Nullable rawPath)
{
    if (!rawPath || rawPath.length == 0)
        return nil;

    /* Reject leading separators (absolute or UNC paths) and control characters. */
    unichar first = [rawPath characterAtIndex:0];
    if (first == '/' || first == '\\')
        return nil;

    for (NSUInteger i = 0; i < rawPath.length; i++) {
        unichar ch = [rawPath characterAtIndex:i];
        if (ch == 0 || ch < 0x20 || ch == 0x7F || ch == ':')
            return nil;
    }

    NSString *normalized = [rawPath stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    while ([normalized hasSuffix:@"/"]) {
        normalized = [normalized substringToIndex:normalized.length - 1];
    }
    if (normalized.length == 0)
        return nil;

    NSArray<NSString *> *parts = [normalized componentsSeparatedByString:@"/"];
    if (parts.count == 0 || parts.count > kMaxPathDepth)
        return nil;

    for (NSString *part in parts) {
        if (part.length == 0)
            return nil;
        if ([part isEqualToString:@"."] || [part isEqualToString:@".."])
            return nil;
        if ([part lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > kMaxComponentUTF8Bytes)
            return nil;
    }

    return [parts componentsJoinedByString:@"/"];
}

@interface MRClipboardFileEntry ()
@property(nonatomic, assign, readwrite) uint32_t listIndex;
@property(nonatomic, copy, readwrite) NSString *relativePath;
@property(nonatomic, copy, readwrite) NSString *topLevelName;
@property(nonatomic, assign, readwrite) BOOL isDirectory;
@property(nonatomic, assign, readwrite) BOOL hasSize;
@property(nonatomic, assign, readwrite) uint64_t fileSize;
@property(nonatomic, strong, readwrite, nullable) NSDate *modificationDate;
@end

@implementation MRClipboardFileEntry
@end

NSArray<MRClipboardFileEntry *> *_Nullable mr_clipboard_parse_file_group_descriptor_w(
    const uint8_t *_Nullable bytes,
    size_t length,
    uint32_t maxItems)
{
    if (!bytes || length < 4)
        return nil;

    uint32_t count = read_u32_le(bytes);
    if (count == 0)
        return nil;
    if (maxItems > 0 && count > maxItems)
        return nil;

    if ((size_t)count > (length - 4) / kFileDescriptorWireSize)
        return nil;

    NSMutableArray<MRClipboardFileEntry *> *entries = [NSMutableArray arrayWithCapacity:count];
    for (uint32_t i = 0; i < count; i++) {
        const uint8_t *desc = bytes + 4 + (size_t)i * kFileDescriptorWireSize;
        uint32_t flags = read_u32_le(desc);
        uint32_t attrs = read_u32_le(desc + 36);
        uint64_t writeTime = read_u64_le(desc + 56);
        uint32_t sizeHigh = read_u32_le(desc + 64);
        uint32_t sizeLow = read_u32_le(desc + 68);

        const uint8_t *nameBytes = desc + kFileNameOffset;
        size_t nameByteLen = kFileNameMaxChars * 2;
        for (size_t pos = 0; pos + 1 < kFileNameMaxChars * 2; pos += 2) {
            if (nameBytes[pos] == 0 && nameBytes[pos + 1] == 0) {
                nameByteLen = pos;
                break;
            }
        }
        NSString *rawName = [[NSString alloc] initWithBytes:nameBytes
                                                     length:nameByteLen
                                                   encoding:NSUTF16LittleEndianStringEncoding];
        NSString *safePath = mr_clipboard_sanitize_relative_path(rawName);
        if (!safePath)
            return nil;

        NSRange slash = [safePath rangeOfString:@"/"];
        NSString *topLevel = (slash.location == NSNotFound)
            ? safePath
            : [safePath substringToIndex:slash.location];

        MRClipboardFileEntry *entry = [MRClipboardFileEntry new];
        entry.listIndex = i;
        entry.relativePath = safePath;
        entry.topLevelName = topLevel;
        entry.isDirectory = ((flags & kFdAttributes) != 0) && ((attrs & kWinAttrDirectory) != 0);
        entry.hasSize = !entry.isDirectory && ((flags & kFdFileSize) != 0);
        entry.fileSize = entry.hasSize
            ? (((uint64_t)sizeHigh << 32) | (uint64_t)sizeLow)
            : 0;
        entry.modificationDate = ((flags & kFdWriteTime) != 0)
            ? date_from_windows_filetime(writeTime)
            : nil;
        [entries addObject:entry];
    }
    return [entries copy];
}

/* ---------- Local -> Remote file set ---------- */

@interface MRClipboardLocalFileItem : NSObject
@property(nonatomic, copy) NSString *localPath;
@property(nonatomic, copy) NSString *windowsRelativePath;
@property(nonatomic, assign) BOOL isDirectory;
@property(nonatomic, assign) uint64_t fileSize;
@property(nonatomic, strong, nullable) NSDate *modificationDate;
@end

@implementation MRClipboardLocalFileItem
@end

@interface MRClipboardLocalFileSet ()
@property(nonatomic, copy) NSArray<MRClipboardLocalFileItem *> *items;
@property(nonatomic, strong, readwrite) NSData *descriptorPayload;
@end

static NSData *_Nullable serialize_local_items(NSArray<MRClipboardLocalFileItem *> *items)
{
    if (items.count == 0 || items.count > UINT32_MAX)
        return nil;

    size_t totalBytes = 4 + items.count * kFileDescriptorWireSize;
    NSMutableData *out = [NSMutableData dataWithLength:totalBytes];
    if (!out)
        return nil;

    uint8_t *base = out.mutableBytes;
    write_u32_le(base, (uint32_t)items.count);

    for (NSUInteger i = 0; i < items.count; i++) {
        MRClipboardLocalFileItem *item = items[i];
        NSData *utf16 = [item.windowsRelativePath
            dataUsingEncoding:NSUTF16LittleEndianStringEncoding];
        if (!utf16 || utf16.length == 0 || utf16.length > (kFileNameMaxChars - 1) * 2)
            return nil;

        uint8_t *desc = base + 4 + i * kFileDescriptorWireSize;
        uint32_t flags = kFdUnicode | kFdAttributes | kFdProgressUI;
        uint32_t attrs = item.isDirectory ? kWinAttrDirectory : kWinAttrNormal;
        if (!item.isDirectory)
            flags |= kFdFileSize;
        uint64_t filetime = windows_filetime_from_date(item.modificationDate);
        if (filetime != 0)
            flags |= kFdWriteTime;

        write_u32_le(desc, flags);
        write_u32_le(desc + 36, attrs);
        if (filetime != 0)
            write_u64_le(desc + 56, filetime);
        if (!item.isDirectory) {
            write_u32_le(desc + 64, (uint32_t)(item.fileSize >> 32));
            write_u32_le(desc + 68, (uint32_t)(item.fileSize & 0xFFFFFFFFULL));
        }
        memcpy(desc + kFileNameOffset, utf16.bytes, utf16.length);
    }
    return [out copy];
}

static NSString *_Nullable unique_top_level_name(NSString *baseName,
                                                 NSMutableSet<NSString *> *usedLower)
{
    NSString *sanitized = mr_clipboard_sanitize_relative_path(baseName);
    if (!sanitized || [sanitized containsString:@"/"])
        return nil;

    if (![usedLower containsObject:sanitized.lowercaseString]) {
        [usedLower addObject:sanitized.lowercaseString];
        return sanitized;
    }

    NSString *stem = sanitized.stringByDeletingPathExtension;
    NSString *ext = sanitized.pathExtension;
    for (NSUInteger suffix = 2; suffix < 1000; suffix++) {
        NSString *candidate = ext.length > 0
            ? [NSString stringWithFormat:@"%@ (%lu).%@", stem, (unsigned long)suffix, ext]
            : [NSString stringWithFormat:@"%@ (%lu)", sanitized, (unsigned long)suffix];
        if (![usedLower containsObject:candidate.lowercaseString]) {
            [usedLower addObject:candidate.lowercaseString];
            return candidate;
        }
    }
    return nil;
}

static BOOL append_local_directory_children(NSString *dirPath,
                                            NSString *winPrefix,
                                            uint32_t maxItems,
                                            NSMutableArray<MRClipboardLocalFileItem *> *outItems,
                                            BOOL *outPermissionDenied)
{
    DIR *dir = opendir(dirPath.fileSystemRepresentation);
    if (!dir) {
        if ((errno == EPERM || errno == EACCES) && outPermissionDenied)
            *outPermissionDenied = YES;
        return NO;
    }
    closedir(dir);

    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *dirURL = [NSURL fileURLWithPath:dirPath isDirectory:YES];
    NSArray<NSURLResourceKey> *keys = @[
        NSURLIsDirectoryKey,
        NSURLIsRegularFileKey,
        NSURLIsSymbolicLinkKey,
        NSURLFileSizeKey,
        NSURLContentModificationDateKey,
    ];
    __block BOOL deniedInTree = NO;
    NSDirectoryEnumerator<NSURL *> *enumerator =
        [fm enumeratorAtURL:dirURL
        includingPropertiesForKeys:keys
                           options:0
                      errorHandler:^BOOL(NSURL *url, NSError *error) {
                          (void)url;
                          if (is_permission_error(error)) {
                              deniedInTree = YES;
                              return NO;
                          }
                          return YES;
                      }];

    NSString *baseCanonical = dirURL.URLByResolvingSymlinksInPath.path;
    if (![baseCanonical hasSuffix:@"/"])
        baseCanonical = [baseCanonical stringByAppendingString:@"/"];

    for (NSURL *child in enumerator) {
        if (outItems.count >= maxItems)
            return NO;

        NSNumber *isSymlink = nil;
        [child getResourceValue:&isSymlink forKey:NSURLIsSymbolicLinkKey error:nil];
        if (isSymlink.boolValue)
            continue;

        NSNumber *isDir = nil;
        NSNumber *isReg = nil;
        [child getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
        [child getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:nil];
        if (!isDir.boolValue && !isReg.boolValue)
            continue;

        NSString *childCanonical = child.URLByResolvingSymlinksInPath.path;
        if (![childCanonical hasPrefix:baseCanonical])
            continue;
        NSString *subRel = [childCanonical substringFromIndex:baseCanonical.length];
        NSString *safeRel = mr_clipboard_sanitize_relative_path(subRel);
        if (!safeRel)
            continue;

        NSString *winRel = [NSString stringWithFormat:@"%@\\%@",
                            winPrefix,
                            [safeRel stringByReplacingOccurrencesOfString:@"/" withString:@"\\"]];
        NSData *utf16 = [winRel dataUsingEncoding:NSUTF16LittleEndianStringEncoding];
        if (!utf16 || utf16.length > (kFileNameMaxChars - 1) * 2)
            return NO;

        NSNumber *sizeNum = nil;
        NSDate *mtime = nil;
        [child getResourceValue:&sizeNum forKey:NSURLFileSizeKey error:nil];
        [child getResourceValue:&mtime forKey:NSURLContentModificationDateKey error:nil];

        MRClipboardLocalFileItem *item = [MRClipboardLocalFileItem new];
        item.localPath = child.path;
        item.windowsRelativePath = winRel;
        item.isDirectory = isDir.boolValue;
        item.fileSize = isDir.boolValue ? 0 : sizeNum.unsignedLongLongValue;
        item.modificationDate = mtime;
        [outItems addObject:item];
    }
    if (deniedInTree) {
        if (outPermissionDenied)
            *outPermissionDenied = YES;
        return NO;
    }
    return YES;
}

static BOOL is_supported_image_extension(NSString *path)
{
    NSString *ext = path.pathExtension.lowercaseString;
    if (ext.length == 0)
        return NO;
    static NSSet<NSString *> *exts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exts = [NSSet setWithArray:@[
            @"png", @"jpg", @"jpeg", @"webp", @"gif",
            @"bmp", @"tif", @"tiff", @"heic", @"heif",
        ]];
    });
    return [exts containsObject:ext];
}

@implementation MRClipboardLocalFileSet

- (uint32_t)count
{
    return (uint32_t)self.items.count;
}

- (BOOL)hasSingleImageFile
{
    if (self.items.count != 1)
        return NO;
    MRClipboardLocalFileItem *item = self.items[0];
    if (item.isDirectory || item.fileSize == 0 ||
        item.fileSize > MR_CLIPBOARD_SINGLE_IMAGE_BITMAP_MAX_BYTES)
        return NO;
    return is_supported_image_extension(item.localPath);
}

- (nullable NSData *)loadSingleImagePNGData
{
    if (!self.hasSingleImageFile)
        return nil;
    MRClipboardLocalFileItem *item = self.items[0];
    int fd = open(item.localPath.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) {
        if (errno == EPERM || errno == EACCES)
            report_file_access_denied(errno);
        return nil;
    }

    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 ||
        (uint64_t)st.st_size > MR_CLIPBOARD_SINGLE_IMAGE_BITMAP_MAX_BYTES) {
        close(fd);
        return nil;
    }

    size_t fileSize = (size_t)st.st_size;
    NSMutableData *raw = [NSMutableData dataWithLength:fileSize];
    if (!raw) {
        close(fd);
        return nil;
    }

    uint8_t *dst = raw.mutableBytes;
    size_t totalRead = 0;
    while (totalRead < fileSize) {
        ssize_t n = read(fd, dst + totalRead, fileSize - totalRead);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            close(fd);
            return nil;
        }
        if (n == 0)
            break;
        totalRead += (size_t)n;
    }
    close(fd);
    if (totalRead != fileSize)
        return nil;

    NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:raw];
    if (!rep)
        return nil;
    if ([item.localPath.pathExtension.lowercaseString isEqualToString:@"png"])
        return [raw copy];
    return [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

+ (nullable instancetype)fileSetFromPasteboard:(NSPasteboard *)pasteboard
                                      maxItems:(uint32_t)maxItems
{
    return [self fileSetFromPasteboard:pasteboard maxItems:maxItems permissionDenied:NULL];
}

+ (nullable instancetype)fileSetFromPasteboard:(NSPasteboard *)pasteboard
                                      maxItems:(uint32_t)maxItems
                              permissionDenied:(BOOL *_Nullable)outPermissionDenied
{
    if (outPermissionDenied)
        *outPermissionDenied = NO;
    NSArray<NSURL *> *urls = [self fileURLsFromPasteboard:pasteboard];
    return urls.count
        ? [self fileSetFromFileURLs:urls maxItems:maxItems permissionDenied:outPermissionDenied]
        : nil;
}

+ (nullable NSArray<NSURL *> *)fileURLsFromPasteboard:(NSPasteboard *)pasteboard
{
    if (!pasteboard)
        return nil;
    if (mr_clipboard_pasteboard_has_remote_file_marker(pasteboard))
        return nil;

    NSArray<NSPasteboardType> *types = pasteboard.types;
    if (![types containsObject:NSPasteboardTypeFileURL])
        return nil;

    NSArray *objects = [pasteboard readObjectsForClasses:@[[NSURL class]]
                                                 options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (objects.count == 0)
        return nil;

    NSMutableArray<NSURL *> *urls = [NSMutableArray arrayWithCapacity:objects.count];
    for (id obj in objects) {
        if ([obj isKindOfClass:[NSURL class]] && ((NSURL *)obj).isFileURL)
            [urls addObject:obj];
    }
    return [urls copy];
}

+ (nullable instancetype)fileSetFromFileURLs:(NSArray<NSURL *> *)urls
                                    maxItems:(uint32_t)maxItems
{
    return [self fileSetFromFileURLs:urls maxItems:maxItems permissionDenied:NULL];
}

+ (nullable instancetype)fileSetFromFileURLs:(NSArray<NSURL *> *)urls
                                    maxItems:(uint32_t)maxItems
                            permissionDenied:(BOOL *_Nullable)outPermissionDenied
{
    if (outPermissionDenied)
        *outPermissionDenied = NO;
    if (urls.count == 0)
        return nil;
    uint32_t limit = maxItems > 0 ? maxItems : MR_CLIPBOARD_FILE_MAX_ITEMS;

    NSMutableArray<MRClipboardLocalFileItem *> *collected = [NSMutableArray array];
    NSMutableSet<NSString *> *usedTopNames = [NSMutableSet set];
    BOOL sawPermissionDenied = NO;
    int lastPermissionErrno = EPERM;

    for (NSURL *rawURL in urls) {
        if (collected.count >= limit)
            return nil;
        if (!rawURL.isFileURL)
            continue;

        NSURL *resolved = rawURL.isFileReferenceURL ? rawURL.filePathURL : rawURL;
        if (!resolved)
            continue;
        NSURL *url = resolved.URLByStandardizingPath;
        struct stat st;
        if (lstat(url.fileSystemRepresentation, &st) != 0) {
            if (errno == EPERM || errno == EACCES) {
                sawPermissionDenied = YES;
                lastPermissionErrno = errno;
            }
            continue;
        }
        if (S_ISLNK(st.st_mode))
            continue;

        BOOL isDir = S_ISDIR(st.st_mode);
        BOOL isReg = S_ISREG(st.st_mode);
        if (!isDir && !isReg)
            continue;

        NSString *topName = unique_top_level_name(url.lastPathComponent, usedTopNames);
        if (!topName)
            continue;

        MRClipboardLocalFileItem *top = [MRClipboardLocalFileItem new];
        top.localPath = url.path;
        top.windowsRelativePath = topName;
        top.isDirectory = isDir;
        top.fileSize = isDir ? 0 : (uint64_t)st.st_size;
        top.modificationDate = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)st.st_mtimespec.tv_sec];
        [collected addObject:top];

        if (isDir) {
            BOOL dirDenied = NO;
            if (!append_local_directory_children(url.path, topName, limit, collected, &dirDenied)) {
                if (dirDenied) {
                    sawPermissionDenied = YES;
                    lastPermissionErrno = EPERM;
                    if (outPermissionDenied)
                        *outPermissionDenied = YES;
                    report_file_access_denied(lastPermissionErrno);
                }
                return nil;
            }
        }
    }

    if (sawPermissionDenied) {
        if (outPermissionDenied)
            *outPermissionDenied = YES;
        report_file_access_denied(lastPermissionErrno);
        if (collected.count == 0)
            return nil;
    }

    if (collected.count == 0)
        return nil;

    NSData *payload = serialize_local_items(collected);
    if (!payload)
        return nil;

    MRClipboardLocalFileSet *set = [MRClipboardLocalFileSet new];
    set.items = [collected copy];
    set.descriptorPayload = payload;
    return set;
}

- (BOOL)sizeForListIndex:(uint32_t)listIndex outSize:(uint64_t *)outSize
{
    if (!outSize || listIndex >= self.items.count)
        return NO;
    MRClipboardLocalFileItem *item = self.items[listIndex];
    if (item.isDirectory)
        return NO;

    struct stat st;
    if (lstat(item.localPath.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode))
        return NO;
    *outSize = (uint64_t)st.st_size;
    return YES;
}

- (nullable NSData *)readRangeForListIndex:(uint32_t)listIndex
                                    offset:(uint64_t)offset
                                    length:(uint32_t)length
                                  outError:(BOOL *)outError
{
    if (outError)
        *outError = NO;
    if (listIndex >= self.items.count) {
        if (outError) *outError = YES;
        return nil;
    }

    MRClipboardLocalFileItem *item = self.items[listIndex];
    if (item.isDirectory) {
        if (outError) *outError = YES;
        return nil;
    }

    int fd = open(item.localPath.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) {
        if (errno == EPERM || errno == EACCES)
            report_file_access_denied(errno);
        if (outError) *outError = YES;
        return nil;
    }

    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        if (outError) *outError = YES;
        return nil;
    }

    uint64_t fileSize = (uint64_t)st.st_size;
    if (offset >= fileSize || length == 0) {
        close(fd);
        return [NSData data];
    }

    uint64_t remaining = fileSize - offset;
    uint32_t capped = length > MR_CLIPBOARD_FILE_SERVE_MAX_CHUNK_BYTES
        ? MR_CLIPBOARD_FILE_SERVE_MAX_CHUNK_BYTES
        : length;
    size_t toRead = remaining < (uint64_t)capped ? (size_t)remaining : (size_t)capped;

    NSMutableData *buffer = [NSMutableData dataWithLength:toRead];
    if (!buffer) {
        close(fd);
        if (outError) *outError = YES;
        return nil;
    }

    uint8_t *dst = buffer.mutableBytes;
    size_t totalRead = 0;
    while (totalRead < toRead) {
        ssize_t n = pread(fd, dst + totalRead, toRead - totalRead, (off_t)(offset + totalRead));
        if (n < 0) {
            if (errno == EINTR)
                continue;
            close(fd);
            if (outError) *outError = YES;
            return nil;
        }
        if (n == 0)
            break;
        totalRead += (size_t)n;
    }
    close(fd);

    buffer.length = totalRead;
    return [buffer copy];
}

@end

/* ---------- Cache directory management ---------- */

NSString *mr_clipboard_default_cache_root(void)
{
    NSString *home = NSHomeDirectory();
    if (home.length > 0) {
        return [[home stringByAppendingPathComponent:@"Library/Caches/MacRemote"]
            stringByAppendingPathComponent:@"Clipboard"];
    }
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"MacRemote-Clipboard"];
}

static uint64_t directory_disk_bytes(NSString *path)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDirectoryEnumerator<NSURL *> *en =
        [fm enumeratorAtURL:[NSURL fileURLWithPath:path isDirectory:YES]
        includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey]
                           options:0
                      errorHandler:nil];
    uint64_t total = 0;
    for (NSURL *url in en) {
        NSNumber *isReg = nil;
        [url getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:nil];
        if (!isReg.boolValue)
            continue;
        NSNumber *sz = nil;
        [url getResourceValue:&sz forKey:NSURLFileSizeKey error:nil];
        total += sz.unsignedLongLongValue;
    }
    return total;
}

void mr_clipboard_prune_cache(NSString *cacheRoot,
                              NSTimeInterval ttlSeconds,
                              uint64_t maxBytes,
                              NSString *_Nullable preserveDirectoryName)
{
    if (cacheRoot.length == 0)
        return;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:cacheRoot error:nil];
    if (names.count == 0)
        return;

    NSDate *now = [NSDate date];
    NSMutableArray<NSDictionary *> *survivors = [NSMutableArray array];
    uint64_t totalBytes = 0;

    for (NSString *name in names) {
        if (preserveDirectoryName && [name isEqualToString:preserveDirectoryName])
            continue;
        NSString *full = [cacheRoot stringByAppendingPathComponent:name];
        NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
        NSDate *mtime = attrs[NSFileModificationDate] ?: [NSDate distantPast];
        if (ttlSeconds > 0 && [now timeIntervalSinceDate:mtime] > ttlSeconds) {
            [fm removeItemAtPath:full error:nil];
            continue;
        }
        uint64_t bytes = directory_disk_bytes(full);
        totalBytes += bytes;
        [survivors addObject:@{
            @"path": full,
            @"mtime": mtime,
            @"bytes": @(bytes),
        }];
    }

    if (maxBytes == 0 || totalBytes <= maxBytes)
        return;

    [survivors sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(NSDate *)a[@"mtime"] compare:(NSDate *)b[@"mtime"]];
    }];

    for (NSDictionary *entry in survivors) {
        if (totalBytes <= maxBytes)
            break;
        NSString *path = entry[@"path"];
        uint64_t bytes = [entry[@"bytes"] unsignedLongLongValue];
        [fm removeItemAtPath:path error:nil];
        totalBytes = totalBytes > bytes ? totalBytes - bytes : 0;
    }
}

BOOL mr_clipboard_pasteboard_has_remote_file_marker(NSPasteboard *pasteboard)
{
    if (!pasteboard)
        return NO;
    return [pasteboard.types containsObject:MRClipboardRemoteFileMarkerType];
}

/* ---------- Remote -> Local on-demand puller ---------- */

@interface MRClipboardTopLevelGroup : NSObject
@property(nonatomic, copy) NSString *name;
@property(nonatomic, assign) BOOL isDirectory;
@property(nonatomic, strong) NSMutableArray<MRClipboardFileEntry *> *entries;
@property(nonatomic, strong, nullable) NSURL *materializedURL;
@end

@implementation MRClipboardTopLevelGroup
@end

@interface MRClipboardRemoteFileBatch ()
- (nullable NSURL *)materializeTopLevelIndex:(NSUInteger)groupIndex;
- (nullable NSURL *)materializeTopLevelIndexWhileLocked:(NSUInteger)groupIndex;
- (void)providerFinished;
@end

/* A reply may arrive after the offer that requested it has been replaced. */
static _Atomic(uint32_t) mr_next_file_stream_id = 1;

@interface MRClipboardLazyItemProvider : NSObject <NSPasteboardItemDataProvider>
@property(nonatomic, strong) MRClipboardRemoteFileBatch *batch;
@property(nonatomic, assign) NSUInteger groupIndex;
@property(nonatomic, assign) BOOL finishedReported;
@end

@implementation MRClipboardLazyItemProvider

- (void)pasteboard:(NSPasteboard *)pasteboard
              item:(NSPasteboardItem *)item
provideDataForType:(NSPasteboardType)type
{
    (void)pasteboard;
    if (![type isEqualToString:NSPasteboardTypeFileURL])
        return;

    NSURL *url = [self.batch materializeTopLevelIndex:self.groupIndex];
    if (url) {
        [item setString:url.absoluteString forType:NSPasteboardTypeFileURL];
    }
}

- (void)pasteboardFinishedWithDataProvider:(NSPasteboard *)pasteboard
{
    (void)pasteboard;
    if (!self.finishedReported) {
        self.finishedReported = YES;
        [self.batch providerFinished];
    }
}

@end

@implementation MRClipboardRemoteFileBatch {
    pthread_mutex_t _mutex;
    pthread_cond_t _cond;
    NSLock *_materializationLock;
    MRClipboardFilePolicy _policy;
    NSArray<MRClipboardTopLevelGroup *> *_groups;
    MRClipboardSendFileContentsRequestBlock _sendRequest;
    MRClipboardUnlockClipDataBlock _unlockClipData;

    BOOL _cancelled;
    BOOL _unlocked;
    NSUInteger _activeProviders;
    NSUInteger _materializedGroups;
    uint64_t _transferredBytes;
    NSString *_batchDirName;
    NSString *_batchDirPath;

    /* Single in-flight FileContentsRequest/Response rendezvous state. */
    BOOL _waiting;
    uint32_t _waitingStreamId;
    uint32_t _waitingBytes;
    BOOL _responseReady;
    BOOL _responseOK;
    NSData *_responseData;
}

- (void)dealloc
{
    [self cancel];
    pthread_cond_destroy(&_cond);
    pthread_mutex_destroy(&_mutex);
}

+ (nullable instancetype)batchWithDescriptorBytes:(const uint8_t *)bytes
                                           length:(size_t)length
                                           policy:(MRClipboardFilePolicy)policy
                                        cacheRoot:(nullable NSString *)cacheRoot
                                   haveClipDataId:(BOOL)haveClipDataId
                                       clipDataId:(uint32_t)clipDataId
                                      sendRequest:(MRClipboardSendFileContentsRequestBlock)sendRequest
                                   unlockClipData:(nullable MRClipboardUnlockClipDataBlock)unlockClipData
{
    if (!bytes || length < 4 || !sendRequest)
        return nil;

    uint32_t rawCount = read_u32_le(bytes);
    if (rawCount == 0)
        return nil;

    BOOL rejectedByLimit = NO;
    NSArray<MRClipboardFileEntry *> *entries = nil;

    if (policy.maxItems > 0 && rawCount > policy.maxItems) {
        rejectedByLimit = YES;
    } else {
        entries = mr_clipboard_parse_file_group_descriptor_w(bytes, length, policy.maxItems);
        if (!entries || entries.count == 0)
            return nil;
    }

    NSMutableArray<MRClipboardTopLevelGroup *> *groups = [NSMutableArray array];
    NSMutableDictionary<NSString *, MRClipboardTopLevelGroup *> *byName = [NSMutableDictionary dictionary];
    uint64_t knownTotal = 0;

    if (rejectedByLimit) {
        /* Keep a single rejected placeholder so Cmd+V fails immediately without
         * transferring bytes and without pasting stale prior clipboard contents. */
        MRClipboardTopLevelGroup *placeholder = [MRClipboardTopLevelGroup new];
        placeholder.name = @"oversized";
        placeholder.isDirectory = NO;
        placeholder.entries = [NSMutableArray array];
        [groups addObject:placeholder];
    } else {
        for (MRClipboardFileEntry *entry in entries) {
            if (entry.hasSize) {
                if (UINT64_MAX - knownTotal < entry.fileSize)
                    knownTotal = UINT64_MAX;
                else
                    knownTotal += entry.fileSize;
            }

            NSString *groupKey = entry.topLevelName.lowercaseString;
            MRClipboardTopLevelGroup *group = byName[groupKey];
            if (!group) {
                group = [MRClipboardTopLevelGroup new];
                group.name = entry.topLevelName;
                group.isDirectory = entry.isDirectory || [entry.relativePath containsString:@"/"];
                group.entries = [NSMutableArray array];
                byName[groupKey] = group;
                [groups addObject:group];
            } else if (entry.isDirectory || [entry.relativePath containsString:@"/"]) {
                group.isDirectory = YES;
            }
            [group.entries addObject:entry];
        }

        if (policy.maxPullBytes > 0 && knownTotal > policy.maxPullBytes)
            rejectedByLimit = YES;
    }

    MRClipboardRemoteFileBatch *batch = [MRClipboardRemoteFileBatch new];
    if (!batch)
        return nil;
    pthread_mutex_init(&batch->_mutex, NULL);
    pthread_cond_init(&batch->_cond, NULL);
    batch->_materializationLock = [NSLock new];
    batch->_policy = policy;
    batch->_groups = [groups copy];
    batch->_sendRequest = [sendRequest copy];
    batch->_unlockClipData = [unlockClipData copy];
    batch->_knownTotalBytes = knownTotal;
    batch->_rejectedByLimit = rejectedByLimit;
    batch->_hasClipDataId = haveClipDataId;
    batch->_clipDataId = clipDataId;
    batch->_cacheRoot = cacheRoot.length > 0 ? [cacheRoot copy] : mr_clipboard_default_cache_root();
    if (rejectedByLimit) {
        [batch unlockRemoteIfNeeded];
    }
    return batch;
}

- (NSUInteger)topLevelCount
{
    return _groups.count;
}

- (void)unlockRemoteIfNeeded
{
    MRClipboardUnlockClipDataBlock unlockBlock = nil;
    uint32_t clipId = 0;

    pthread_mutex_lock(&_mutex);
    if (_hasClipDataId && !_unlocked && _unlockClipData) {
        _unlocked = YES;
        unlockBlock = _unlockClipData;
        clipId = _clipDataId;
    }
    pthread_mutex_unlock(&_mutex);

    if (unlockBlock)
        unlockBlock(clipId);
}

- (void)cancel
{
    pthread_mutex_lock(&_mutex);
    _cancelled = YES;
    pthread_cond_broadcast(&_cond);
    pthread_mutex_unlock(&_mutex);
    [self unlockRemoteIfNeeded];
}

- (void)providerFinished
{
    BOOL shouldUnlock = NO;
    pthread_mutex_lock(&_mutex);
    if (_activeProviders > 0)
        _activeProviders--;
    if (_activeProviders == 0)
        shouldUnlock = YES;
    pthread_mutex_unlock(&_mutex);

    if (shouldUnlock)
        [self unlockRemoteIfNeeded];
}

- (BOOL)writeLazyItemsToPasteboard:(NSPasteboard *)pasteboard
                    outChangeCount:(nullable NSInteger *)outChangeCount
{
    if (!pasteboard || _groups.count == 0)
        return NO;

    NSMutableArray<NSPasteboardItem *> *items = [NSMutableArray arrayWithCapacity:_groups.count];
    NSData *emptyMarker = [NSData data];

    pthread_mutex_lock(&_mutex);
    _activeProviders = _groups.count;
    pthread_mutex_unlock(&_mutex);

    for (NSUInteger i = 0; i < _groups.count; i++) {
        MRClipboardLazyItemProvider *provider = [MRClipboardLazyItemProvider new];
        provider.batch = self;
        provider.groupIndex = i;

        NSPasteboardItem *item = [NSPasteboardItem new];
        if (![item setDataProvider:provider forTypes:@[NSPasteboardTypeFileURL]])
            return NO;
        [item setData:emptyMarker forType:MRClipboardRemoteFileMarkerType];
        [item setData:emptyMarker forType:MRClipboardTransientMarkerType];
        [items addObject:item];
    }

    [pasteboard clearContents];
    BOOL ok = [pasteboard writeObjects:items];
    if (ok && outChangeCount)
        *outChangeCount = pasteboard.changeCount;
    return ok;
}

- (void)handleFileContentsResponseForStreamId:(uint32_t)streamId
                                           ok:(BOOL)ok
                                        bytes:(const uint8_t *_Nullable)bytes
                                       length:(size_t)length
{
    pthread_mutex_lock(&_mutex);
    if (!_cancelled && _waiting && !_responseReady && _waitingStreamId == streamId) {
        _responseReady = YES;
        _responseOK = ok && length <= _waitingBytes && (length == 0 || bytes);
        if (_responseOK)
            _responseData = length ? [NSData dataWithBytes:bytes length:length] : [NSData data];
        pthread_cond_signal(&_cond);
    }
    pthread_mutex_unlock(&_mutex);
}

- (BOOL)requestFileContentsWithListIndex:(uint32_t)listIndex
                                   flags:(uint32_t)flags
                                  offset:(uint64_t)offset
                             cbRequested:(uint32_t)cbRequested
                           totalDeadline:(uint64_t)totalDeadlineMs
                                 outData:(NSData *_Nullable *_Nonnull)outData
{
    *outData = nil;

    uint64_t now = monotonic_ms();
    if (now >= totalDeadlineMs)
        return NO;

    pthread_mutex_lock(&_mutex);
    if (_cancelled) {
        pthread_mutex_unlock(&_mutex);
        return NO;
    }
    uint32_t streamId;
    do {
        streamId = atomic_fetch_add_explicit(&mr_next_file_stream_id, 1, memory_order_relaxed);
    } while (streamId == 0);
    _waiting = YES;
    _waitingStreamId = streamId;
    _waitingBytes = cbRequested;
    _responseReady = NO;
    _responseOK = NO;
    _responseData = nil;
    BOOL haveClip = _hasClipDataId;
    uint32_t clipId = _clipDataId;
    MRClipboardSendFileContentsRequestBlock sendBlock = _sendRequest;
    pthread_mutex_unlock(&_mutex);

    BOOL sent = sendBlock(streamId, listIndex, flags, offset, cbRequested, haveClip, clipId);
    if (!sent) {
        pthread_mutex_lock(&_mutex);
        if (_waitingStreamId == streamId)
            _waiting = NO;
        pthread_mutex_unlock(&_mutex);
        return NO;
    }

    uint64_t idleMs = _policy.idleTimeoutMs > 0
        ? _policy.idleTimeoutMs
        : MR_CLIPBOARD_FILE_PULL_IDLE_TIMEOUT_MS;
    uint64_t waitEndMs = monotonic_ms() + idleMs;
    if (waitEndMs > totalDeadlineMs)
        waitEndMs = totalDeadlineMs;

    BOOL succeeded = NO;
    NSData *payload = nil;

    pthread_mutex_lock(&_mutex);
    while (!_cancelled && !_responseReady) {
        uint64_t cur = monotonic_ms();
        if (cur >= waitEndMs)
            break;
        uint64_t remMs = waitEndMs - cur;

        struct timeval tv;
        gettimeofday(&tv, NULL);
        uint64_t absUsec = (uint64_t)tv.tv_sec * 1000000ULL + (uint64_t)tv.tv_usec + remMs * 1000ULL;
        struct timespec ts;
        ts.tv_sec = (time_t)(absUsec / 1000000ULL);
        ts.tv_nsec = (long)((absUsec % 1000000ULL) * 1000ULL);

        int rc = pthread_cond_timedwait(&_cond, &_mutex, &ts);
        if (rc == ETIMEDOUT)
            break;
    }

    if (!_cancelled && _responseReady && _responseOK) {
        succeeded = YES;
        payload = _responseData;
    }
    _waiting = NO;
    _responseData = nil;
    pthread_mutex_unlock(&_mutex);

    if (succeeded)
        *outData = payload;
    return succeeded;
}

- (BOOL)ensureBatchDirectory
{
    if (_batchDirPath.length > 0)
        return YES;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = @{NSFilePosixPermissions: @(0700)};
    if (![fm createDirectoryAtPath:_cacheRoot withIntermediateDirectories:YES attributes:attrs error:nil])
        return NO;

    NSString *dirName = [[NSUUID UUID] UUIDString];
    NSString *fullPath = [_cacheRoot stringByAppendingPathComponent:dirName];
    if (![fm createDirectoryAtPath:fullPath withIntermediateDirectories:NO attributes:attrs error:nil])
        return NO;

    _batchDirName = dirName;
    _batchDirPath = fullPath;

    NSString *rootCopy = [_cacheRoot copy];
    NSTimeInterval ttl = _policy.cacheTTLSeconds;
    uint64_t maxBytes = _policy.cacheMaxBytes;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            mr_clipboard_prune_cache(rootCopy, ttl, maxBytes, dirName);
        }
    });
    return YES;
}

static BOOL write_all_fd(int fd, const uint8_t *bytes, size_t length)
{
    size_t written = 0;
    while (written < length) {
        ssize_t n = write(fd, bytes + written, length - written);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return NO;
        }
        written += (size_t)n;
    }
    return YES;
}

- (BOOL)pullFileEntry:(MRClipboardFileEntry *)entry
               toPath:(NSString *)destPath
        totalDeadline:(uint64_t)totalDeadlineMs
{
    uint64_t expectedSize = entry.fileSize;
    if (!entry.hasSize) {
        NSData *sizeData = nil;
        if (![self requestFileContentsWithListIndex:entry.listIndex
                                              flags:MR_CLIPBOARD_FILECONTENTS_SIZE
                                             offset:0
                                        cbRequested:8
                                      totalDeadline:totalDeadlineMs
                                            outData:&sizeData]) {
            return NO;
        }
        if (!mr_clipboard_decode_u64_le(sizeData.bytes, sizeData.length, &expectedSize))
            return NO;
    }

    if (_policy.maxPullBytes > 0) {
        if (expectedSize > _policy.maxPullBytes ||
            _transferredBytes > _policy.maxPullBytes - expectedSize) {
            fprintf(stderr, "MacRemote clipboard: remote file paste rejected (size limit exceeded)\n");
            return NO;
        }
    }

    NSString *parentDir = destPath.stringByDeletingLastPathComponent;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm createDirectoryAtPath:parentDir
       withIntermediateDirectories:YES
                        attributes:@{NSFilePosixPermissions: @(0700)}
                             error:nil]) {
        return NO;
    }

    int fd = open(destPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0)
        return NO;

    uint32_t chunkSize = _policy.chunkBytes > 0
        ? _policy.chunkBytes
        : MR_CLIPBOARD_FILE_PULL_CHUNK_BYTES;
    uint64_t offset = 0;
    BOOL ok = YES;

    while (offset < expectedSize) {
        uint64_t remaining = expectedSize - offset;
        uint32_t ask = remaining < (uint64_t)chunkSize ? (uint32_t)remaining : chunkSize;
        NSData *chunk = nil;
        if (![self requestFileContentsWithListIndex:entry.listIndex
                                              flags:MR_CLIPBOARD_FILECONTENTS_RANGE
                                             offset:offset
                                        cbRequested:ask
                                      totalDeadline:totalDeadlineMs
                                            outData:&chunk]) {
            ok = NO;
            break;
        }
        if (chunk.length == 0) {
            /* Unexpected early EOF before expectedSize. */
            ok = NO;
            break;
        }
        if (chunk.length > remaining ||
            (_policy.maxPullBytes > 0 && _transferredBytes + chunk.length > _policy.maxPullBytes)) {
            ok = NO;
            break;
        }
        if (!write_all_fd(fd, chunk.bytes, chunk.length)) {
            ok = NO;
            break;
        }
        offset += chunk.length;
        _transferredBytes += chunk.length;
    }

    close(fd);
    if (!ok) {
        unlink(destPath.fileSystemRepresentation);
        return NO;
    }

    if (entry.modificationDate) {
        [fm setAttributes:@{NSFileModificationDate: entry.modificationDate}
             ofItemAtPath:destPath
                    error:nil];
    }
    return YES;
}

- (nullable NSURL *)materializeTopLevelIndex:(NSUInteger)groupIndex
{
    /* Each batch has one response slot. Its lock must not block replies or cancel. */
    [_materializationLock lock];
    @try {
        return [self materializeTopLevelIndexWhileLocked:groupIndex];
    } @finally {
        [_materializationLock unlock];
    }
}

- (nullable NSURL *)materializeTopLevelIndexWhileLocked:(NSUInteger)groupIndex
{
    if (groupIndex >= _groups.count)
        return nil;

    if (_rejectedByLimit) {
        fprintf(stderr,
                "MacRemote clipboard: remote file paste skipped (exceeds %llu-byte or %u-item limit)\n",
                (unsigned long long)_policy.maxPullBytes, _policy.maxItems);
        [self unlockRemoteIfNeeded];
        return nil;
    }

    MRClipboardTopLevelGroup *group = _groups[groupIndex];
    if (group.materializedURL)
        return group.materializedURL;

    pthread_mutex_lock(&_mutex);
    BOOL cancelled = _cancelled;
    pthread_mutex_unlock(&_mutex);
    if (cancelled)
        return nil;

    if (![self ensureBatchDirectory])
        return nil;

    NSString *topPath = [_batchDirPath stringByAppendingPathComponent:group.name];
    NSFileManager *fm = [NSFileManager defaultManager];
    uint64_t totalMs = _policy.totalTimeoutMs > 0
        ? _policy.totalTimeoutMs
        : MR_CLIPBOARD_FILE_PULL_TOTAL_TIMEOUT_MS;
    uint64_t deadline = monotonic_ms() + totalMs;

    if (group.isDirectory) {
        if (![fm createDirectoryAtPath:topPath
           withIntermediateDirectories:YES
                            attributes:@{NSFilePosixPermissions: @(0700)}
                                 error:nil]) {
            return nil;
        }
    }

    for (MRClipboardFileEntry *entry in group.entries) {
        NSString *entryPath = [_batchDirPath stringByAppendingPathComponent:entry.relativePath];
        if (entry.isDirectory) {
            if (![fm createDirectoryAtPath:entryPath
               withIntermediateDirectories:YES
                                attributes:@{NSFilePosixPermissions: @(0700)}
                                     error:nil]) {
                [fm removeItemAtPath:topPath error:nil];
                return nil;
            }
        } else {
            if (![self pullFileEntry:entry toPath:entryPath totalDeadline:deadline]) {
                [fm removeItemAtPath:topPath error:nil];
                return nil;
            }
        }
    }

    NSURL *resultURL = [NSURL fileURLWithPath:topPath isDirectory:group.isDirectory];
    group.materializedURL = resultURL;

    BOOL allDone = NO;
    pthread_mutex_lock(&_mutex);
    _materializedGroups++;
    allDone = (_materializedGroups >= _groups.count);
    pthread_mutex_unlock(&_mutex);

    if (allDone)
        [self unlockRemoteIfNeeded];

    return resultURL;
}

@end

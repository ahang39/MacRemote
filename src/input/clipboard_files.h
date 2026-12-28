#ifndef MACREMOTE_CLIPBOARD_FILES_H
#define MACREMOTE_CLIPBOARD_FILES_H

#import <AppKit/AppKit.h>
#include <stdbool.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

/* Default safety bounds for remote -> local on-demand file paste. */
#define MR_CLIPBOARD_FILE_MAX_PULL_BYTES (256ULL * 1024ULL * 1024ULL)
#define MR_CLIPBOARD_FILE_MAX_ITEMS 4096U
#define MR_CLIPBOARD_FILE_PULL_CHUNK_BYTES (256U * 1024U)
#define MR_CLIPBOARD_FILE_SERVE_MAX_CHUNK_BYTES (4U * 1024U * 1024U)
#define MR_CLIPBOARD_SINGLE_IMAGE_BITMAP_MAX_BYTES (20ULL * 1024ULL * 1024ULL)
#define MR_CLIPBOARD_FILE_PULL_TOTAL_TIMEOUT_MS 30000ULL
#define MR_CLIPBOARD_FILE_PULL_IDLE_TIMEOUT_MS 5000ULL
#define MR_CLIPBOARD_FILE_CACHE_TTL_SECONDS (30.0 * 60.0)
#define MR_CLIPBOARD_FILE_CACHE_MAX_BYTES (1024ULL * 1024ULL * 1024ULL)

/* Standard MS-RDPECLIP format names for Windows file transfer. */
#define MR_CLIPBOARD_FORMAT_NAME_FILEGROUPW "FileGroupDescriptorW"
#define MR_CLIPBOARD_FORMAT_NAME_FILECONTENTS "FileContents"
#define MR_CLIPBOARD_FORMAT_NAME_DROPEFFECT "Preferred DropEffect"

/* Custom marker placed on lazy remote-file pasteboard items so local polling
 * never accidentally triggers its own data provider. */
extern NSPasteboardType const MRClipboardRemoteFileMarkerType;
extern NSPasteboardType const MRClipboardTransientMarkerType;

/* Distributed notification posted (with no filenames/paths) when macOS TCC
 * denies local file access during RDP clipboard copy/paste. */
#define MR_CLIPBOARD_FILE_ACCESS_DENIED_NOTIFICATION "dev.macremote.fileAccessDenied"

/* MS-RDPECLIP FileContents flags (mirrored here to keep this module decoupled
 * from FreeRDP headers for standalone compilation and testing). */
#define MR_CLIPBOARD_FILECONTENTS_SIZE 0x00000001U
#define MR_CLIPBOARD_FILECONTENTS_RANGE 0x00000002U

typedef struct {
    uint64_t maxPullBytes;
    uint32_t maxItems;
    uint32_t chunkBytes;
    uint64_t totalTimeoutMs;
    uint64_t idleTimeoutMs;
    NSTimeInterval cacheTTLSeconds;
    uint64_t cacheMaxBytes;
} MRClipboardFilePolicy;

MRClipboardFilePolicy mr_clipboard_file_default_policy(void);

@interface MRClipboardFileEntry : NSObject
@property(nonatomic, assign, readonly) uint32_t listIndex;
@property(nonatomic, copy, readonly) NSString *relativePath;
@property(nonatomic, copy, readonly) NSString *topLevelName;
@property(nonatomic, assign, readonly) BOOL isDirectory;
@property(nonatomic, assign, readonly) BOOL hasSize;
@property(nonatomic, assign, readonly) uint64_t fileSize;
@property(nonatomic, strong, readonly, nullable) NSDate *modificationDate;
@end

/* Validates and normalizes a Windows relative path from FILEDESCRIPTORW into a
 * safe POSIX relative path (rejecting traversal, drives, UNC, control chars). */
NSString *_Nullable mr_clipboard_sanitize_relative_path(NSString *_Nullable rawPath);

/* Parses a Windows FILEGROUPDESCRIPTORW payload into validated entries. */
NSArray<MRClipboardFileEntry *> *_Nullable mr_clipboard_parse_file_group_descriptor_w(
    const uint8_t *_Nullable bytes,
    size_t length,
    uint32_t maxItems);

/* Local -> Remote immutable snapshot captured when macOS copies files/folders. */
@interface MRClipboardLocalFileSet : NSObject
@property(nonatomic, assign, readonly) uint32_t count;
@property(nonatomic, strong, readonly) NSData *descriptorPayload;
@property(nonatomic, assign, readonly) BOOL hasSingleImageFile;

+ (nullable NSArray<NSURL *> *)fileURLsFromPasteboard:(NSPasteboard *)pasteboard;
+ (nullable instancetype)fileSetFromPasteboard:(NSPasteboard *)pasteboard
                                      maxItems:(uint32_t)maxItems;
+ (nullable instancetype)fileSetFromPasteboard:(NSPasteboard *)pasteboard
                                      maxItems:(uint32_t)maxItems
                              permissionDenied:(BOOL *_Nullable)outPermissionDenied;
+ (nullable instancetype)fileSetFromFileURLs:(NSArray<NSURL *> *)urls
                                    maxItems:(uint32_t)maxItems;
+ (nullable instancetype)fileSetFromFileURLs:(NSArray<NSURL *> *)urls
                                    maxItems:(uint32_t)maxItems
                            permissionDenied:(BOOL *_Nullable)outPermissionDenied;

- (BOOL)sizeForListIndex:(uint32_t)listIndex outSize:(uint64_t *)outSize;
- (nullable NSData *)readRangeForListIndex:(uint32_t)listIndex
                                    offset:(uint64_t)offset
                                    length:(uint32_t)length
                                  outError:(BOOL *)outError;
/* Lazily reads and converts a single copied image file to PNG bytes for
 * remote chat apps (e.g. Windows Teams/WeChat) that paste PNG/DIB bitmaps. */
- (nullable NSData *)loadSingleImagePNGData;
@end

/* Encodes an unsigned 64-bit integer as MS-RDPECLIP 8-byte little-endian size. */
NSData *mr_clipboard_encode_u64_le(uint64_t value);
BOOL mr_clipboard_decode_u64_le(const uint8_t *_Nullable bytes, size_t length, uint64_t *outValue);
/* Encodes Windows CFSTR_PREFERREDDROPEFFECT = DROPEFFECT_COPY (1, 4-byte LE). */
NSData *mr_clipboard_encode_drop_effect_copy(void);

/* Transport hooks supplied by either the RDP server or RDP client bridge. */
typedef BOOL (^MRClipboardSendFileContentsRequestBlock)(uint32_t streamId,
                                                        uint32_t listIndex,
                                                        uint32_t dwFlags,
                                                        uint64_t offset,
                                                        uint32_t cbRequested,
                                                        BOOL haveClipDataId,
                                                        uint32_t clipDataId);
typedef void (^MRClipboardUnlockClipDataBlock)(uint32_t clipDataId);

/* Remote -> Local on-demand file batch backed by NSPasteboardItemDataProvider. */
@interface MRClipboardRemoteFileBatch : NSObject
@property(nonatomic, assign, readonly) NSUInteger topLevelCount;
@property(nonatomic, assign, readonly) uint64_t knownTotalBytes;
@property(nonatomic, assign, readonly) BOOL rejectedByLimit;
@property(nonatomic, assign, readonly) BOOL hasClipDataId;
@property(nonatomic, assign, readonly) uint32_t clipDataId;
@property(nonatomic, copy, readonly) NSString *cacheRoot;

+ (nullable instancetype)batchWithDescriptorBytes:(const uint8_t *)bytes
                                           length:(size_t)length
                                           policy:(MRClipboardFilePolicy)policy
                                        cacheRoot:(nullable NSString *)cacheRoot
                                   haveClipDataId:(BOOL)haveClipDataId
                                       clipDataId:(uint32_t)clipDataId
                                      sendRequest:(MRClipboardSendFileContentsRequestBlock)sendRequest
                                   unlockClipData:(nullable MRClipboardUnlockClipDataBlock)unlockClipData;

/* Writes lazy NSPasteboardItems for top-level entries only (no content pull).
 * Returns YES on success and writes the resulting board changeCount. */
- (BOOL)writeLazyItemsToPasteboard:(NSPasteboard *)pasteboard
                    outChangeCount:(nullable NSInteger *)outChangeCount;

/* Called from the RDP channel thread when a FileContentsResponse arrives. */
- (void)handleFileContentsResponseForStreamId:(uint32_t)streamId
                                           ok:(BOOL)ok
                                        bytes:(const uint8_t *_Nullable)bytes
                                       length:(size_t)length;

/* Cancels any in-flight wait and unlocks remote clipDataId if still held. */
- (void)cancel;
@end

/* Cache directory helpers. */
NSString *mr_clipboard_default_cache_root(void);
void mr_clipboard_prune_cache(NSString *cacheRoot,
                              NSTimeInterval ttlSeconds,
                              uint64_t maxBytes,
                              NSString *_Nullable preserveDirectoryName);

/* Checks whether a pasteboard currently holds MacRemote's own lazy remote files
 * without triggering any NSPasteboardItemDataProvider callback. */
BOOL mr_clipboard_pasteboard_has_remote_file_marker(NSPasteboard *pasteboard);

NS_ASSUME_NONNULL_END

#endif

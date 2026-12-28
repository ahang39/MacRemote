#import <AppKit/AppKit.h>
#import "../src/input/clipboard_files.h"

#include <dispatch/dispatch.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define MUST(x) do { if (!(x)) { \
    fprintf(stderr, "FAIL clipboard_files line %d: %s\n", __LINE__, #x); exit(1); } \
} while (0)

static NSString *make_temp_dir(NSString *prefix)
{
    NSString *tmpl = [NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-XXXXXX", prefix]];
    char buf[1024];
    MUST(strlcpy(buf, tmpl.fileSystemRepresentation, sizeof(buf)) < sizeof(buf));
    char *created = mkdtemp(buf);
    MUST(created != NULL);
    return [NSString stringWithUTF8String:created];
}

static NSData *build_descriptor_w(NSArray<NSDictionary *> *specs)
{
    const size_t kDescSize = 592;
    NSMutableData *out = [NSMutableData dataWithLength:4 + specs.count * kDescSize];
    uint8_t *base = out.mutableBytes;
    uint32_t count = (uint32_t)specs.count;
    base[0] = (uint8_t)(count & 0xFF);
    base[1] = (uint8_t)((count >> 8) & 0xFF);
    base[2] = (uint8_t)((count >> 16) & 0xFF);
    base[3] = (uint8_t)((count >> 24) & 0xFF);

    for (NSUInteger i = 0; i < specs.count; i++) {
        NSDictionary *spec = specs[i];
        uint8_t *d = base + 4 + i * kDescSize;
        BOOL isDir = [spec[@"dir"] boolValue];
        NSNumber *sizeNum = spec[@"size"];
        uint32_t flags = 0x80000000U | 0x00000004U; /* FD_UNICODE | FD_ATTRIBUTES */
        uint32_t attrs = isDir ? 0x10U : 0x80U;
        if (!isDir && sizeNum != nil)
            flags |= 0x00000040U; /* FD_FILESIZE */

        d[0] = (uint8_t)(flags & 0xFF);
        d[1] = (uint8_t)((flags >> 8) & 0xFF);
        d[2] = (uint8_t)((flags >> 16) & 0xFF);
        d[3] = (uint8_t)((flags >> 24) & 0xFF);

        d[36] = (uint8_t)(attrs & 0xFF);
        d[37] = (uint8_t)((attrs >> 8) & 0xFF);

        if (!isDir && sizeNum != nil) {
            uint64_t sz = sizeNum.unsignedLongLongValue;
            uint32_t hi = (uint32_t)(sz >> 32);
            uint32_t lo = (uint32_t)(sz & 0xFFFFFFFFULL);
            d[64] = (uint8_t)(hi & 0xFF);
            d[65] = (uint8_t)((hi >> 8) & 0xFF);
            d[66] = (uint8_t)((hi >> 16) & 0xFF);
            d[67] = (uint8_t)((hi >> 24) & 0xFF);
            d[68] = (uint8_t)(lo & 0xFF);
            d[69] = (uint8_t)((lo >> 8) & 0xFF);
            d[70] = (uint8_t)((lo >> 16) & 0xFF);
            d[71] = (uint8_t)((lo >> 24) & 0xFF);
        }

        NSString *name = spec[@"name"];
        NSData *utf16 = [name dataUsingEncoding:NSUTF16LittleEndianStringEncoding];
        MUST(utf16 != nil && utf16.length <= 259 * 2);
        memcpy(d + 72, utf16.bytes, utf16.length);
    }
    return out;
}

static void test_path_sanitization(void)
{
    MUST([mr_clipboard_sanitize_relative_path(@"hello.txt") isEqualToString:@"hello.txt"]);
    MUST([mr_clipboard_sanitize_relative_path(@"dir\\sub\\中文🦊.png")
          isEqualToString:@"dir/sub/中文🦊.png"]);
    MUST([mr_clipboard_sanitize_relative_path(@"folder\\") isEqualToString:@"folder"]);

    MUST(mr_clipboard_sanitize_relative_path(nil) == nil);
    MUST(mr_clipboard_sanitize_relative_path(@"") == nil);
    MUST(mr_clipboard_sanitize_relative_path(@"/etc/passwd") == nil);
    MUST(mr_clipboard_sanitize_relative_path(@"\\Windows\\System32") == nil);
    MUST(mr_clipboard_sanitize_relative_path(@"\\\\server\\share\\a.txt") == nil);
    MUST(mr_clipboard_sanitize_relative_path(@"C:\\secret.txt") == nil);
    MUST(mr_clipboard_sanitize_relative_path(@"..\\escape.txt") == nil);
    MUST(mr_clipboard_sanitize_relative_path(@"dir\\..\\escape.txt") == nil);
    MUST(mr_clipboard_sanitize_relative_path(@"dir\\.\\file.txt") == nil);
    MUST(mr_clipboard_sanitize_relative_path(@"dir\\\\empty.txt") == nil);
    MUST(mr_clipboard_sanitize_relative_path(@"bad\nname.txt") == nil);
}

static void test_local_file_set_and_descriptor_roundtrip(void)
{
    NSString *srcRoot = make_temp_dir(@"mr-clip-src");
    NSFileManager *fm = [NSFileManager defaultManager];

    NSString *singleFile = [srcRoot stringByAppendingPathComponent:@"note.txt"];
    NSData *noteData = [@"Hello MacRemote!\n第二行" dataUsingEncoding:NSUTF8StringEncoding];
    MUST([noteData writeToFile:singleFile atomically:YES]);

    NSString *folder = [srcRoot stringByAppendingPathComponent:@"Pack"];
    NSString *subDir = [folder stringByAppendingPathComponent:@"Sub"];
    MUST([fm createDirectoryAtPath:subDir withIntermediateDirectories:YES attributes:nil error:nil]);
    NSString *nestedFile = [subDir stringByAppendingPathComponent:@"payload.bin"];
    NSMutableData *binData = [NSMutableData dataWithLength:9000];
    uint8_t *bytes = binData.mutableBytes;
    for (NSUInteger i = 0; i < binData.length; i++)
        bytes[i] = (uint8_t)((i * 31 + 7) & 0xFF);
    MUST([binData writeToFile:nestedFile atomically:YES]);

    /* Symlinks inside copied directories must be skipped rather than followed. */
    NSString *symPath = [folder stringByAppendingPathComponent:@"escape-link"];
    MUST(symlink("/etc/hosts", symPath.fileSystemRepresentation) == 0);

    MRClipboardLocalFileSet *set = [MRClipboardLocalFileSet
        fileSetFromFileURLs:@[
            [NSURL fileURLWithPath:singleFile],
            [NSURL fileURLWithPath:folder],
        ]
                   maxItems:MR_CLIPBOARD_FILE_MAX_ITEMS];
    MUST(set != nil);
    MUST(set.count == 4); /* note.txt, Pack, Pack\Sub, Pack\Sub\payload.bin */

    NSArray<MRClipboardFileEntry *> *parsed = mr_clipboard_parse_file_group_descriptor_w(
        set.descriptorPayload.bytes, set.descriptorPayload.length, MR_CLIPBOARD_FILE_MAX_ITEMS);
    MUST(parsed != nil && parsed.count == 4);
    MUST([parsed[0].relativePath isEqualToString:@"note.txt"] && !parsed[0].isDirectory);
    MUST(parsed[0].hasSize && parsed[0].fileSize == noteData.length);

    uint64_t queriedSize = 0;
    MUST([set sizeForListIndex:0 outSize:&queriedSize] && queriedSize == noteData.length);
    BOOL err = NO;
    NSData *part1 = [set readRangeForListIndex:0 offset:0 length:5 outError:&err];
    MUST(!err && [part1 isEqualToData:[noteData subdataWithRange:NSMakeRange(0, 5)]]);
    NSData *eofPart = [set readRangeForListIndex:0 offset:noteData.length + 10 length:16 outError:&err];
    MUST(!err && eofPart != nil && eofPart.length == 0);

    /* Find nested binary index and verify range reads match original bytes. */
    uint32_t binIndex = UINT32_MAX;
    for (MRClipboardFileEntry *entry in parsed) {
        if ([entry.relativePath isEqualToString:@"Pack/Sub/payload.bin"])
            binIndex = entry.listIndex;
    }
    MUST(binIndex != UINT32_MAX);
    NSData *slice = [set readRangeForListIndex:binIndex offset:4096 length:2048 outError:&err];
    MUST(!err && [slice isEqualToData:[binData subdataWithRange:NSMakeRange(4096, 2048)]]);
    MUST(!set.hasSingleImageFile);

    /* Single image file exposes lazy PNG conversion (PNG passthrough + JPEG transcode),
     * while multiple image files or non-image files do not. */
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL pixelsWide:4 pixelsHigh:4 bitsPerSample:8
        samplesPerPixel:4 hasAlpha:YES isPlanar:NO
        colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    MUST(rep != nil);
    [rep setColor:[NSColor systemOrangeColor] atX:0 y:0];
    NSData *pngBytes = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    NSData *jpgBytes = [rep representationUsingType:NSBitmapImageFileTypeJPEG properties:@{}];
    MUST(pngBytes.length > 0 && jpgBytes.length > 0);

    NSString *pngPath = [srcRoot stringByAppendingPathComponent:@"shot.png"];
    NSString *jpgPath = [srcRoot stringByAppendingPathComponent:@"photo.JPG"];
    MUST([pngBytes writeToFile:pngPath atomically:YES]);
    MUST([jpgBytes writeToFile:jpgPath atomically:YES]);

    MRClipboardLocalFileSet *singlePng = [MRClipboardLocalFileSet
        fileSetFromFileURLs:@[[NSURL fileURLWithPath:pngPath]]
                   maxItems:MR_CLIPBOARD_FILE_MAX_ITEMS];
    MUST(singlePng != nil && singlePng.hasSingleImageFile);
    MUST([[singlePng loadSingleImagePNGData] isEqualToData:pngBytes]);

    MRClipboardLocalFileSet *singleJpg = [MRClipboardLocalFileSet
        fileSetFromFileURLs:@[[NSURL fileURLWithPath:jpgPath]]
                   maxItems:MR_CLIPBOARD_FILE_MAX_ITEMS];
    MUST(singleJpg != nil && singleJpg.hasSingleImageFile);
    NSData *convertedPng = [singleJpg loadSingleImagePNGData];
    MUST(convertedPng.length > 8);
    NSBitmapImageRep *decoded = [NSBitmapImageRep imageRepWithData:convertedPng];
    MUST(decoded != nil && decoded.pixelsWide == 4 && decoded.pixelsHigh == 4);

    MRClipboardLocalFileSet *twoImages = [MRClipboardLocalFileSet
        fileSetFromFileURLs:@[[NSURL fileURLWithPath:pngPath], [NSURL fileURLWithPath:jpgPath]]
                   maxItems:MR_CLIPBOARD_FILE_MAX_ITEMS];
    MUST(twoImages != nil && !twoImages.hasSingleImageFile);
    MUST([twoImages loadSingleImagePNGData] == nil);

    [fm removeItemAtPath:srcRoot error:nil];
}

static void test_lazy_ondemand_pull_folder_and_multifile(void)
{
    NSString *cacheRoot = make_temp_dir(@"mr-clip-cache");
    NSFileManager *fm = [NSFileManager defaultManager];

    NSData *fileA = [@"Alpha content" dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableData *fileB = [NSMutableData dataWithLength:10000];
    uint8_t *bBytes = fileB.mutableBytes;
    for (NSUInteger i = 0; i < fileB.length; i++)
        bBytes[i] = (uint8_t)((i * 17 + 3) & 0xFF);

    /* File 0: top-level file with unknown size in descriptor (must query SIZE on demand).
     * File 1-3: folder "Docs" with nested "Docs\\nested\\report.bin" (known size, multi-chunk). */
    NSData *desc = build_descriptor_w(@[
        @{@"name": @"alpha.txt", @"dir": @NO},
        @{@"name": @"Docs", @"dir": @YES},
        @{@"name": @"Docs\\nested", @"dir": @YES},
        @{@"name": @"Docs\\nested\\report.bin", @"dir": @NO, @"size": @(fileB.length)},
    ]);

    __block int requestCount = 0;
    __block int sizeRequestCount = 0;
    __block int rangeRequestCount = 0;
    __block int unlockCount = 0;
    __block uint32_t unlockedId = 0;
    __block MRClipboardRemoteFileBatch *batchRef = nil;

    MRClipboardFilePolicy policy = mr_clipboard_file_default_policy();
    policy.chunkBytes = 3000; /* Force multiple chunks for fileB. */
    policy.totalTimeoutMs = 5000;
    policy.idleTimeoutMs = 2000;

    MRClipboardRemoteFileBatch *batch = [MRClipboardRemoteFileBatch
        batchWithDescriptorBytes:desc.bytes
                          length:desc.length
                          policy:policy
                       cacheRoot:cacheRoot
                  haveClipDataId:YES
                      clipDataId:42
                     sendRequest:^BOOL(uint32_t streamId,
                                       uint32_t listIndex,
                                       uint32_t dwFlags,
                                       uint64_t offset,
                                       uint32_t cbRequested,
                                       BOOL haveClipDataId,
                                       uint32_t clipDataId) {
                         MUST(haveClipDataId && clipDataId == 42);
                         requestCount++;
                         NSData *source = (listIndex == 0) ? fileA : (listIndex == 3 ? fileB : nil);
                         MUST(source != nil);

                         dispatch_async(dispatch_get_global_queue(0, 0), ^{
                             if (dwFlags & MR_CLIPBOARD_FILECONTENTS_SIZE) {
                                 sizeRequestCount++;
                                 NSData *sz = mr_clipboard_encode_u64_le(source.length);
                                 [batchRef handleFileContentsResponseForStreamId:streamId
                                                                              ok:YES
                                                                           bytes:sz.bytes
                                                                          length:sz.length];
                             } else if (dwFlags & MR_CLIPBOARD_FILECONTENTS_RANGE) {
                                 rangeRequestCount++;
                                 NSUInteger off = (NSUInteger)offset;
                                 NSUInteger len = off < source.length
                                     ? MIN((NSUInteger)cbRequested, source.length - off)
                                     : 0;
                                 const uint8_t *ptr = len ? ((const uint8_t *)source.bytes + off) : NULL;
                                 [batchRef handleFileContentsResponseForStreamId:streamId
                                                                              ok:YES
                                                                           bytes:ptr
                                                                          length:len];
                             }
                         });
                         return YES;
                     }
                  unlockClipData:^(uint32_t clipDataId) {
                      unlockCount++;
                      unlockedId = clipDataId;
                  }];
    batchRef = batch;
    MUST(batch != nil);
    MUST(batch.topLevelCount == 2); /* Only alpha.txt and Docs (not nested children!). */
    MUST(!batch.rejectedByLimit);

    NSPasteboard *pb = [NSPasteboard pasteboardWithUniqueName];
    NSInteger changeCount = -1;
    MUST([batch writeLazyItemsToPasteboard:pb outChangeCount:&changeCount]);
    MUST(changeCount == pb.changeCount);

    /* Inspecting pasteboard metadata MUST NOT trigger any file download! */
    MUST(mr_clipboard_pasteboard_has_remote_file_marker(pb));
    MUST([MRClipboardLocalFileSet fileURLsFromPasteboard:pb] == nil);
    MUST([pb.types containsObject:NSPasteboardTypeFileURL]);
    MUST([pb.types containsObject:MRClipboardTransientMarkerType]);
    MUST([pb stringForType:NSPasteboardTypeString] == nil);
    MUST(requestCount == 0);
    MUST(unlockCount == 0);

    /* Simulate paste: read file URLs from the pasteboard. */
    NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[[NSURL class]]
                                               options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    MUST(urls.count == 2);
    MUST(sizeRequestCount == 1);
    MUST(rangeRequestCount >= 4);
    MUST(unlockCount == 1 && unlockedId == 42);

    NSData *gotA = [NSData dataWithContentsOfURL:urls[0]];
    MUST([gotA isEqualToData:fileA]);
    NSString *gotBPath = [[urls[1].path stringByAppendingPathComponent:@"nested"]
        stringByAppendingPathComponent:@"report.bin"];
    NSData *gotB = [NSData dataWithContentsOfFile:gotBPath];
    MUST([gotB isEqualToData:fileB]);

    /* Second paste from the same clipboard must hit pboard cache with zero new requests. */
    int beforeSecondPaste = requestCount;
    NSArray<NSURL *> *urls2 = [pb readObjectsForClasses:@[[NSURL class]]
                                                options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    MUST(urls2.count == 2);
    MUST(requestCount == beforeSecondPaste);

    /* Legacy NSFilenamesPboardType (used by Electron / chat apps) must be synthesized automatically. */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray<NSString *> *legacyPaths = [pb propertyListForType:NSFilenamesPboardType];
#pragma clang diagnostic pop
    MUST(legacyPaths.count == 2);
    MUST([legacyPaths[0] isEqualToString:urls[0].path]);
    MUST([legacyPaths[1] isEqualToString:urls[1].path]);

    [pb releaseGlobally];
    [fm removeItemAtPath:cacheRoot error:nil];
}

static void test_oversized_rejection_and_timeout_cancellation(void)
{
    NSString *cacheRoot = make_temp_dir(@"mr-clip-limits");
    NSFileManager *fm = [NSFileManager defaultManager];

    /* 1. Oversized file declared in descriptor -> immediate reject, 0 requests, immediate unlock. */
    NSData *bigDesc = build_descriptor_w(@[
        @{@"name": @"huge.iso", @"dir": @NO, @"size": @(500ULL * 1024ULL * 1024ULL)},
    ]);
    __block int bigRequests = 0;
    __block int bigUnlocks = 0;

    MRClipboardFilePolicy policy = mr_clipboard_file_default_policy();
    policy.maxPullBytes = 1024 * 1024; /* 1 MB limit */
    MRClipboardRemoteFileBatch *bigBatch = [MRClipboardRemoteFileBatch
        batchWithDescriptorBytes:bigDesc.bytes
                          length:bigDesc.length
                          policy:policy
                       cacheRoot:cacheRoot
                  haveClipDataId:YES
                      clipDataId:99
                     sendRequest:^BOOL(uint32_t s, uint32_t l, uint32_t f, uint64_t o,
                                       uint32_t c, BOOL h, uint32_t id) {
                         (void)s; (void)l; (void)f; (void)o; (void)c; (void)h; (void)id;
                         bigRequests++;
                         return YES;
                     }
                  unlockClipData:^(uint32_t clipDataId) {
                      (void)clipDataId;
                      bigUnlocks++;
                  }];
    MUST(bigBatch != nil);
    MUST(bigBatch.rejectedByLimit);
    MUST(bigUnlocks == 1);

    NSPasteboard *pb = [NSPasteboard pasteboardWithUniqueName];
    MUST([bigBatch writeLazyItemsToPasteboard:pb outChangeCount:NULL]);
    NSArray *urls = [pb readObjectsForClasses:@[[NSURL class]]
                                      options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    MUST(urls.count == 0);
    MUST(bigRequests == 0);
    [pb releaseGlobally];

    /* 2. Stalled transfer -> bounded idle timeout returns cleanly without hanging. */
    NSData *smallDesc = build_descriptor_w(@[
        @{@"name": @"stalled.bin", @"dir": @NO, @"size": @(1024)},
    ]);
    MRClipboardFilePolicy fastTimeout = mr_clipboard_file_default_policy();
    fastTimeout.idleTimeoutMs = 150;
    fastTimeout.totalTimeoutMs = 500;
    __block int stalledRequests = 0;

    MRClipboardRemoteFileBatch *stalledBatch = [MRClipboardRemoteFileBatch
        batchWithDescriptorBytes:smallDesc.bytes
                          length:smallDesc.length
                          policy:fastTimeout
                       cacheRoot:cacheRoot
                  haveClipDataId:NO
                      clipDataId:0
                     sendRequest:^BOOL(uint32_t s, uint32_t l, uint32_t f, uint64_t o,
                                       uint32_t c, BOOL h, uint32_t id) {
                         (void)s; (void)l; (void)f; (void)o; (void)c; (void)h; (void)id;
                         stalledRequests++;
                         return YES; /* Intentionally never reply. */
                     }
                  unlockClipData:nil];
    MUST(stalledBatch != nil);

    NSPasteboard *pb2 = [NSPasteboard pasteboardWithUniqueName];
    MUST([stalledBatch writeLazyItemsToPasteboard:pb2 outChangeCount:NULL]);
    NSDate *start = [NSDate date];
    NSArray *urls2 = [pb2 readObjectsForClasses:@[[NSURL class]]
                                        options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    NSTimeInterval elapsed = [[NSDate date] timeIntervalSinceDate:start];
    MUST(urls2.count == 0);
    MUST(stalledRequests == 1);
    MUST(elapsed < 2.0);
    [pb2 releaseGlobally];

    /* 2b. Cancelling mid-wait (e.g. disconnect or new copy) wakes immediately without waiting for timeout. */
    MRClipboardFilePolicy longTimeout = mr_clipboard_file_default_policy();
    longTimeout.idleTimeoutMs = 5000;
    longTimeout.totalTimeoutMs = 10000;
    __block MRClipboardRemoteFileBatch *cancelBatchRef = nil;
    MRClipboardRemoteFileBatch *cancelBatch = [MRClipboardRemoteFileBatch
        batchWithDescriptorBytes:smallDesc.bytes
                          length:smallDesc.length
                          policy:longTimeout
                       cacheRoot:cacheRoot
                  haveClipDataId:YES
                      clipDataId:77
                     sendRequest:^BOOL(uint32_t s, uint32_t l, uint32_t f, uint64_t o,
                                       uint32_t c, BOOL h, uint32_t id) {
                         (void)s; (void)l; (void)f; (void)o; (void)c; (void)h; (void)id;
                         dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC),
                                        dispatch_get_global_queue(0, 0), ^{
                                            [cancelBatchRef cancel];
                                        });
                         return YES;
                     }
                  unlockClipData:nil];
    cancelBatchRef = cancelBatch;
    MUST(cancelBatch != nil);

    NSPasteboard *pb3 = [NSPasteboard pasteboardWithUniqueName];
    MUST([cancelBatch writeLazyItemsToPasteboard:pb3 outChangeCount:NULL]);
    NSDate *cancelStart = [NSDate date];
    NSArray *urls3 = [pb3 readObjectsForClasses:@[[NSURL class]]
                                        options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    NSTimeInterval cancelElapsed = [[NSDate date] timeIntervalSinceDate:cancelStart];
    MUST(urls3.count == 0);
    MUST(cancelElapsed < 1.0);
    [pb3 releaseGlobally];

    /* 3. Cache pruning removes expired and over-quota batches while preserving active one. */
    NSString *oldDir = [cacheRoot stringByAppendingPathComponent:@"old-batch"];
    NSString *newDir = [cacheRoot stringByAppendingPathComponent:@"new-batch"];
    NSString *keepDir = [cacheRoot stringByAppendingPathComponent:@"active-batch"];
    MUST([fm createDirectoryAtPath:oldDir withIntermediateDirectories:YES attributes:nil error:nil]);
    MUST([fm createDirectoryAtPath:newDir withIntermediateDirectories:YES attributes:nil error:nil]);
    MUST([fm createDirectoryAtPath:keepDir withIntermediateDirectories:YES attributes:nil error:nil]);
    NSData *chunk = [NSMutableData dataWithLength:4096];
    MUST([chunk writeToFile:[oldDir stringByAppendingPathComponent:@"a.bin"] atomically:YES]);
    MUST([chunk writeToFile:[newDir stringByAppendingPathComponent:@"b.bin"] atomically:YES]);
    MUST([chunk writeToFile:[keepDir stringByAppendingPathComponent:@"c.bin"] atomically:YES]);
    [fm setAttributes:@{NSFileModificationDate: [NSDate dateWithTimeIntervalSinceNow:-7200]}
         ofItemAtPath:oldDir
                error:nil];

    mr_clipboard_prune_cache(cacheRoot, 1800, 1024, @"active-batch");
    MUST(![fm fileExistsAtPath:oldDir]);
    MUST(![fm fileExistsAtPath:newDir]);
    MUST([fm fileExistsAtPath:keepDir]);

    [fm removeItemAtPath:cacheRoot error:nil];
}

static void test_permission_denied_is_not_silent(void)
{
    if (geteuid() == 0)
        return; /* root bypasses chmod 0000 */
    NSString *root = make_temp_dir(@"mr-clip-perm");
    NSFileManager *fm = [NSFileManager defaultManager];

    /* Unreadable directory fails scan immediately with permissionDenied=YES. */
    NSString *lockedDir = [root stringByAppendingPathComponent:@"LockedDir"];
    MUST([fm createDirectoryAtPath:lockedDir withIntermediateDirectories:YES attributes:nil error:nil]);
    MUST(chmod(lockedDir.fileSystemRepresentation, 0000) == 0);

    BOOL denied = NO;
    MRClipboardLocalFileSet *set = [MRClipboardLocalFileSet
        fileSetFromFileURLs:@[[NSURL fileURLWithPath:lockedDir]]
                   maxItems:MR_CLIPBOARD_FILE_MAX_ITEMS
           permissionDenied:&denied];
    MUST(set == nil);
    MUST(denied == YES);

    /* Unreadable regular file is not eagerly open()'d during copy (avoids slowing
     * large copies or hydrating iCloud placeholders), and reports error on read. */
    NSString *lockedFile = [root stringByAppendingPathComponent:@"secret.txt"];
    MUST([[@"secret" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:lockedFile atomically:YES]);
    MUST(chmod(lockedFile.fileSystemRepresentation, 0000) == 0);

    denied = NO;
    set = [MRClipboardLocalFileSet
        fileSetFromFileURLs:@[[NSURL fileURLWithPath:lockedFile]]
                   maxItems:MR_CLIPBOARD_FILE_MAX_ITEMS
           permissionDenied:&denied];
    MUST(set != nil && !denied);
    BOOL readErr = NO;
    MUST([set readRangeForListIndex:0 offset:0 length:16 outError:&readErr] == nil && readErr);

    chmod(lockedFile.fileSystemRepresentation, 0600);
    chmod(lockedDir.fileSystemRepresentation, 0700);
    [fm removeItemAtPath:root error:nil];
}

int main(void)
{
    @autoreleasepool {
        test_path_sanitization();
        test_local_file_set_and_descriptor_roundtrip();
        test_lazy_ondemand_pull_folder_and_multifile();
        test_oversized_rejection_and_timeout_cancellation();
        test_permission_denied_is_not_silent();
        puts("PASS: clipboard file path safety, descriptor codec, lazy on-demand pull, limits, timeout, permissions and cache pruning");
    }
    return 0;
}

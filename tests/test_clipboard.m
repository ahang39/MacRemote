#import <AppKit/AppKit.h>
#import <freerdp/server/cliprdr.h>
#import "../src/input/mac_clipboard.m"
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define MUST(x) do { if (!(x)) { \
    fprintf(stderr,"FAIL clipboard CRLF line %d: %s\n",__LINE__,#x);exit(1);} \
  } while(0)


static NSData *mockWire;
static UINT32 mockRequested;
static unsigned mockRequestCount;
static UINT32 mockOffered[8];
static UINT32 mockOfferedCount;
static unsigned mockLockCount;
static UINT32 mockLockedId;
static unsigned mockUnlockCount;
static UINT32 mockUnlockedId;
static unsigned mockFileContentRequests;
static UINT32 mockFileContentStreamId;
static NSData *mockFileContentResponseData;
static UINT16 mockFileContentResponseFlags;
static NSData *mockRemoteSourceFile;

/* Pause a synthetic provider at the same point where a slow user-owned
 * pasteboard would block. No real pasteboard access on the test worker. */
@interface MRDelayedBoard : NSObject
@property(nonatomic) NSInteger changeCount;
@property(nonatomic, strong) dispatch_semaphore_t reading;
@property(nonatomic, strong) dispatch_semaphore_t resume;
@end

@implementation MRDelayedBoard
- (NSArray<NSPasteboardType> *)types { return @[NSPasteboardTypeString]; }
- (NSString *)stringForType:(NSPasteboardType)type
{
    MUST([type isEqual:NSPasteboardTypeString]);
    dispatch_semaphore_signal(self.reading);
    MUST(dispatch_semaphore_wait(self.resume, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    return @"superseded";
}
- (NSData *)dataForType:(NSPasteboardType)type
{
    (void)type;
    return nil;
}
@end

static UINT mock_lock(CliprdrServerContext *ctx,
                      const CLIPRDR_LOCK_CLIPBOARD_DATA *lockData)
{
    (void)ctx;
    mockLockCount++;
    mockLockedId = lockData->clipDataId;
    return CHANNEL_RC_OK;
}

static UINT mock_unlock(CliprdrServerContext *ctx,
                        const CLIPRDR_UNLOCK_CLIPBOARD_DATA *unlockData)
{
    (void)ctx;
    mockUnlockCount++;
    mockUnlockedId = unlockData->clipDataId;
    return CHANNEL_RC_OK;
}

static UINT mock_file_contents_response(CliprdrServerContext *ctx,
                                        const CLIPRDR_FILE_CONTENTS_RESPONSE *resp)
{
    (void)ctx;
    mockFileContentResponseFlags = resp->common.msgFlags;
    mockFileContentResponseData = (resp->requestedData && resp->cbRequested > 0)
        ? [NSData dataWithBytes:resp->requestedData length:resp->cbRequested]
        : [NSData data];
    return CHANNEL_RC_OK;
}

static UINT mock_file_contents_request(CliprdrServerContext *ctx,
                                       const CLIPRDR_FILE_CONTENTS_REQUEST *req)
{
    mockFileContentRequests++;
    UINT32 streamId = req->streamId;
    mockFileContentStreamId = streamId;
    UINT32 flags = req->dwFlags;
    uint64_t offset = ((uint64_t)req->nPositionHigh << 32) | req->nPositionLow;
    UINT32 cb = req->cbRequested;
    NSData *src = mockRemoteSourceFile;

    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        CLIPRDR_FILE_CONTENTS_RESPONSE resp = {0};
        resp.common.msgType = CB_FILECONTENTS_RESPONSE;
        resp.streamId = streamId;
        NSData *payload = nil;
        if (flags & FILECONTENTS_SIZE) {
            payload = mr_clipboard_encode_u64_le(src.length);
        } else if (flags & FILECONTENTS_RANGE) {
            NSUInteger off = (NSUInteger)offset;
            NSUInteger len = off < src.length ? MIN((NSUInteger)cb, src.length - off) : 0;
            payload = len ? [src subdataWithRange:NSMakeRange(off, len)] : [NSData data];
        }
        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.cbRequested = (UINT32)payload.length;
        resp.requestedData = payload.length ? payload.bytes : NULL;
        resp.common.dataLen = 4 + resp.cbRequested;
        (void)mr_client_file_contents_response(ctx, &resp);
    });
    return CHANNEL_RC_OK;
}
static UINT mock_response(CliprdrServerContext *ctx,
                          const CLIPRDR_FORMAT_DATA_RESPONSE *response)
{
    (void)ctx;
    MUST(response->common.msgFlags==CB_RESPONSE_OK);
    mockWire=[NSData dataWithBytes:response->requestedFormatData
                            length:response->common.dataLen];
    return CHANNEL_RC_OK;
}
static UINT mock_formats(CliprdrServerContext *ctx,const CLIPRDR_FORMAT_LIST *list)
{
    (void)ctx;
    mockOfferedCount=list->numFormats;
    for (UINT32 i=0;i<list->numFormats && i<8;i++)
        mockOffered[i]=list->formats[i].formatId;
    return CHANNEL_RC_OK;
}
static UINT mock_list_response(CliprdrServerContext *ctx,
                               const CLIPRDR_FORMAT_LIST_RESPONSE *response)
{
    (void)ctx;
    MUST(response->common.msgFlags==CB_RESPONSE_OK);
    return CHANNEL_RC_OK;
}
static UINT mock_request(CliprdrServerContext *ctx,
                         const CLIPRDR_FORMAT_DATA_REQUEST *request)
{
    (void)ctx;
    mockRequested=request->requestedFormatId;
    mockRequestCount++;
    return CHANNEL_RC_OK;
}

static void test_delayed_offer(MRClipboardSession *session)
{
    NSPasteboard *original = mr_clipboard_pasteboard;
    MRDelayedBoard *board = [MRDelayedBoard new];
    board.reading = dispatch_semaphore_create(0);
    board.resume = dispatch_semaphore_create(0);
    mr_clipboard_pasteboard = (id)board;
    session.snapshot = @"original";
    for (unsigned scenario = 0; scenario < 3; ++scenario) {
        board.changeCount = 100 + scenario * 2;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                mr_clipboard_poll();
                dispatch_semaphore_signal(done);
            }
        });
        MUST(dispatch_semaphore_wait(board.reading, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        MUST([mr_clipboard_lock tryLock]);
        if (scenario == 0)
            board.changeCount++;
        else if (scenario == 1) {
            CLIPRDR_FORMAT format = { .formatId = CF_DIB };
            CLIPRDR_FORMAT_LIST list = { .numFormats = 1, .formats = &format };
            MUST(mr_client_format_list(session.channel, &list) == CHANNEL_RC_OK);
            MUST(session.lastChange == board.changeCount && mockRequested == CF_DIB);
            CLIPRDR_FORMAT_DATA_RESPONSE failed = {0};
            failed.common.msgFlags = CB_RESPONSE_FAIL;
            MUST(mr_client_data_response(session.channel, &failed) == CHANNEL_RC_OK);
            MUST(!session.pendingRemoteFormat);
        } else
            session.closing = YES;
        [mr_clipboard_lock unlock];
        dispatch_semaphore_signal(board.resume);
        MUST(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        MUST([session.snapshot isEqualToString:@"original"] && mockOfferedCount == 0);
    }
    session.closing = NO;
    session.lastChange = -1;
    mr_clipboard_last_seen = -1;
    mr_clipboard_pasteboard = original;
}

int main(void) {
 @autoreleasepool {
    const char *examples[]={
        "", "single", "a\nb", "a\rb", "a\r\nb",
        "a\r\r\nb\n\nc\r", "\r\n", "\n\r",
        "你好\n世界", "a\n🦊\rb", NULL
    };
    const char *expected[]={
        "", "single", "a\r\nb", "a\r\nb", "a\r\nb",
        "a\r\n\r\nb\r\n\r\nc\r\n", "\r\n", "\r\n\r\n",
        "你好\r\n世界", "a\r\n🦊\r\nb"
    };
    for (int i=0; examples[i]; i++) {
        NSString *native = [NSString stringWithUTF8String:examples[i]];
        NSString *windows = mr_clipboard_windows_lines(native);
        MUST([windows isEqualToString:[NSString stringWithUTF8String:expected[i]]]);
        MUST([mr_clipboard_windows_lines(windows) isEqualToString:windows]);
        NSString *mac = mr_clipboard_mac_lines(native);
        MUST([mr_clipboard_mac_lines(windows) isEqualToString:mac]);
        NSData *wire = mr_clipboard_encode_unicode(native);
        MUST(wire && wire.length >= 2 && wire.length % 2 == 0);
        const uint8_t *bytes = wire.bytes;
        MUST(bytes[wire.length - 1] == 0 && bytes[wire.length - 2] == 0);
        NSString *parsed = mr_clipboard_decode_unicode(bytes, wire.length);
        MUST([parsed isEqualToString:mac]);

        NSPasteboard *board = [NSPasteboard pasteboardWithUniqueName];
        [board clearContents];
        MUST([board setString:mac forType:NSPasteboardTypeString]);
        MUST([[board stringForType:NSPasteboardTypeString] isEqualToString:mac]);
        [board releaseGlobally];
    }
    /* A Windows DIB round-trips via the Mac's native PNG pasteboard,
     * preserving dimensions and pixels without external conversion tools. */
    NSBitmapImageRep *image=[[NSBitmapImageRep alloc]
         initWithBitmapDataPlanes:NULL pixelsWide:2 pixelsHigh:2 bitsPerSample:8
         samplesPerPixel:4 hasAlpha:YES isPlanar:NO
         colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    MUST(image!=nil);
    [image setColor:[NSColor redColor] atX:0 y:0];
    [image setColor:[NSColor greenColor] atX:1 y:0];
    [image setColor:[NSColor blueColor] atX:0 y:1];
    [image setColor:[NSColor whiteColor] atX:1 y:1];
    NSData *png=[image representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    MUST(png!=nil && png.length>0);
    NSData *dib=mr_clipboard_dib_from_png(png);
    MUST(dib!=nil && dib.length>40);
    NSData *rebuilt=mr_clipboard_png_from_dib(dib.bytes,dib.length);
    MUST(rebuilt!=nil);
    NSBitmapImageRep *converted=[NSBitmapImageRep imageRepWithData:rebuilt];
    MUST(converted.pixelsWide==2 && converted.pixelsHigh==2);
    NSPasteboard *pictureBoard=[NSPasteboard pasteboardWithUniqueName];
    [pictureBoard clearContents];
    MUST([pictureBoard setData:png forType:NSPasteboardTypePNG]);
    mr_clipboard_pasteboard=pictureBoard;
    MUST([mr_clipboard_png_from_pasteboard(mr_board()) isEqualToData:png]);
    mr_clipboard_pasteboard=nil;
    [pictureBoard releaseGlobally];

    /* Protocol callback-level integration. None of this accesses the
     * user's general pasteboard or requires an actual RDP connection. */
    NSPasteboard *remoteBoard=[NSPasteboard pasteboardWithUniqueName];
    [remoteBoard clearContents];
    mr_clipboard_pasteboard=remoteBoard;
    mr_clipboard_lock=[NSRecursiveLock new];
    mr_clipboard_sessions=[NSMutableDictionary dictionary];
    MRClipboardSession *session=[MRClipboardSession new];
    CliprdrServerContext channel={0};
    channel.custom=(__bridge void*)session;
    channel.ServerFormatList=mock_formats;
    channel.ServerFormatListResponse=mock_list_response;
    channel.ServerFormatDataRequest=mock_request;
    channel.ServerFormatDataResponse=mock_response;
    channel.ServerLockClipboardData=mock_lock;
    channel.ServerUnlockClipboardData=mock_unlock;
    channel.ServerFileContentsRequest=mock_file_contents_request;
    channel.ServerFileContentsResponse=mock_file_contents_response;
    channel.useLongFormatNames=TRUE;
    channel.streamFileClipEnabled=TRUE;
    channel.fileClipNoFilePaths=TRUE;
    channel.canLockClipData=TRUE;
    channel.hasHugeFileSupport=TRUE;
    session.channel=&channel;
    session.ready=YES;
    mr_clipboard_sessions[[NSValue valueWithPointer:(void *)0x1234]]=session;

    test_delayed_offer(session);
    MUST([remoteBoard setString:@"initial" forType:NSPasteboardTypeString]);
    MUST(mr_client_capabilities(&channel, NULL) == CHANNEL_RC_OK);
    MUST([session.snapshot isEqualToString:@"initial"]);
    NSInteger initialChange = remoteBoard.changeCount;
    mr_commit_remote_clipboard(session, session.remoteRevision - 1, initialChange, @"obsolete", nil);
    MUST(remoteBoard.changeCount == initialChange);
    MUST([[remoteBoard stringForType:NSPasteboardTypeString] isEqualToString:@"initial"]);

    mr_clipboard_offer_all(session, @"你好\nWorld", png, nil);
    MUST(mockOfferedCount==3);
    MUST(mockOffered[0]==CF_UNICODETEXT);
    MUST(mockOffered[1]==CF_DIB && mockOffered[2]==MR_CLIPBOARD_PNG_FORMAT);
    CLIPRDR_FORMAT_DATA_REQUEST req={0};
    req.requestedFormatId=CF_UNICODETEXT;
    MUST(mr_client_data_request(&channel,&req)==CHANNEL_RC_OK);
    MUST([mr_clipboard_decode_unicode(mockWire.bytes,mockWire.length)
          isEqualToString:@"你好\nWorld"]);
    req.requestedFormatId=CF_DIB;
    MUST(mr_client_data_request(&channel,&req)==CHANNEL_RC_OK);
    MUST(mockWire.length>40);
    req.requestedFormatId=MR_CLIPBOARD_PNG_FORMAT;
    MUST(mr_client_data_request(&channel,&req)==CHANNEL_RC_OK);
    MUST([mockWire isEqualToData:png]);

    CLIPRDR_FORMAT remoteFormat={0};
    remoteFormat.formatId=CF_UNICODETEXT;
    CLIPRDR_FORMAT_LIST remoteList={0};
    remoteList.numFormats=1;
    remoteList.formats=&remoteFormat;
    MUST(mr_client_format_list(&channel,&remoteList)==CHANNEL_RC_OK);
    MUST(mockRequested==CF_UNICODETEXT);
    NSData *remoteText=mr_clipboard_encode_unicode(@"Windows\nMac");
    CLIPRDR_FORMAT_DATA_RESPONSE response={0};
    response.common.msgFlags=CB_RESPONSE_OK;
    response.common.dataLen=(UINT32)remoteText.length;
    response.requestedFormatData=remoteText.bytes;
    MUST(mr_client_data_response(&channel,&response)==CHANNEL_RC_OK);
    MUST([[remoteBoard stringForType:NSPasteboardTypeString]
          isEqualToString:@"Windows\nMac"]);
    NSInteger change=remoteBoard.changeCount;
    MUST(mr_client_data_response(&channel,&response)==CHANNEL_RC_OK);
    MUST(remoteBoard.changeCount==change); /* no clipboard echo loop */
    MUST(mr_clipboard_last_seen==change);

    [remoteBoard clearContents];
    [remoteBoard setString:@"Mac\nnext" forType:NSPasteboardTypeString];
    mr_clipboard_poll();
    MUST([[remoteBoard stringForType:NSPasteboardTypeString]
          isEqualToString:@"Mac\nnext"]);
    MUST([session.snapshot isEqualToString:@"Mac\nnext"]);

    remoteFormat.formatId=CF_DIB;
    MUST(mr_client_format_list(&channel,&remoteList)==CHANNEL_RC_OK);
    MUST(mockRequested==CF_DIB);
    response.common.dataLen=(UINT32)dib.length;
    response.requestedFormatData=dib.bytes;
    MUST(mr_client_data_response(&channel,&response)==CHANNEL_RC_OK);
    MUST([remoteBoard dataForType:NSPasteboardTypePNG]!=nil);

    /* A Windows clipboard can advertise text AND image. Request both formats
       and commit one native pasteboard update containing both. */
    CLIPRDR_FORMAT mixed[] = {
        {.formatId=CF_UNICODETEXT},
        {.formatId=CF_DIB}
    };
    remoteList.numFormats=2;
    remoteList.formats=mixed;
    MUST(mr_client_format_list(&channel,&remoteList)==CHANNEL_RC_OK);
    MUST(mockRequested==CF_UNICODETEXT);
    NSInteger before=remoteBoard.changeCount;
    NSData *mixedText=mr_clipboard_encode_unicode(@"new\nmixed");
    response.common.dataLen=(UINT32)mixedText.length;
    response.requestedFormatData=mixedText.bytes;
    MUST(mr_client_data_response(&channel,&response)==CHANNEL_RC_OK);
    MUST(mockRequested==CF_DIB);
    MUST(remoteBoard.changeCount==before);
    response.common.dataLen=(UINT32)dib.length;
    response.requestedFormatData=dib.bytes;
    MUST(mr_client_data_response(&channel,&response)==CHANNEL_RC_OK);
    MUST([[remoteBoard stringForType:NSPasteboardTypeString]
          isEqualToString:@"new\nmixed"]);
    MUST([remoteBoard dataForType:NSPasteboardTypePNG]!=nil);

    // A new format list cannot change the meaning of an in-flight response.
    remoteList.numFormats = 1;
    remoteList.formats = &remoteFormat;
    remoteFormat.formatId = CF_UNICODETEXT;
    MUST(mr_client_format_list(&channel, &remoteList) == CHANNEL_RC_OK);
    unsigned requests = mockRequestCount;
    remoteFormat.formatId = CF_DIB;
    MUST(mr_client_format_list(&channel, &remoteList) == CHANNEL_RC_OK);
    MUST(mockRequestCount == requests);
    before = remoteBoard.changeCount;
    response.common.dataLen = (UINT32)remoteText.length;
    response.requestedFormatData = remoteText.bytes;
    MUST(mr_client_data_response(&channel, &response) == CHANNEL_RC_OK);
    MUST(mockRequestCount == requests + 1 && mockRequested == CF_DIB);
    MUST(remoteBoard.changeCount == before);
    response.common.dataLen = (UINT32)dib.length;
    response.requestedFormatData = dib.bytes;
    MUST(mr_client_data_response(&channel, &response) == CHANNEL_RC_OK);

    // A later local copy wins over a delayed response.
    remoteFormat.formatId = CF_UNICODETEXT;
    MUST(mr_client_format_list(&channel, &remoteList) == CHANNEL_RC_OK);
    [remoteBoard clearContents];
    MUST([remoteBoard setData:png forType:NSPasteboardTypePNG]);
    before = remoteBoard.changeCount;
    response.common.dataLen = (UINT32)remoteText.length;
    response.requestedFormatData = remoteText.bytes;
    MUST(mr_client_data_response(&channel, &response) == CHANNEL_RC_OK);
    MUST(remoteBoard.changeCount == before);
    MUST([[remoteBoard dataForType:NSPasteboardTypePNG] isEqualToData:png]);

    /* The advertised snapshot must never be substituted with a later copy. */
    mr_clipboard_offer_all(session, @"original\ntext", png, nil);
    [remoteBoard clearContents];
    [remoteBoard setString:@"later" forType:NSPasteboardTypeString];
    req.requestedFormatId=CF_UNICODETEXT;
    MUST(mr_client_data_request(&channel,&req)==CHANNEL_RC_OK);
    MUST([mr_clipboard_decode_unicode(mockWire.bytes,mockWire.length)
          isEqualToString:@"original\ntext"]);

    /* Remote Windows -> Mac lazy file transfer through server CLIPRDR hooks. */
    NSString *tmpRoot = [NSTemporaryDirectory()
        stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
    NSFileManager *fm = [NSFileManager defaultManager];
    MUST([fm createDirectoryAtPath:tmpRoot withIntermediateDirectories:YES attributes:nil error:nil]);
    NSString *srcPath = [tmpRoot stringByAppendingPathComponent:@"report.txt"];
    mockRemoteSourceFile = [@"Windows file payload via CLIPRDR!" dataUsingEncoding:NSUTF8StringEncoding];
    MUST([mockRemoteSourceFile writeToFile:srcPath atomically:YES]);
    MRClipboardLocalFileSet *wireBuilder =
        [MRClipboardLocalFileSet fileSetFromFileURLs:@[[NSURL fileURLWithPath:srcPath]]
                                            maxItems:MR_CLIPBOARD_FILE_MAX_ITEMS];
    MUST(wireBuilder != nil);

    NSString *cacheDir = [tmpRoot stringByAppendingPathComponent:@"cache"];
    mr_clipboard_cache_root_override = cacheDir;
    CLIPRDR_FORMAT fileFmt = {
        .formatId = 0xC123,
        .formatName = (char *)MR_CLIPBOARD_FORMAT_NAME_FILEGROUPW,
    };
    remoteList.numFormats = 1;
    remoteList.formats = &fileFmt;
    MUST(mr_client_format_list(&channel, &remoteList) == CHANNEL_RC_OK);
    MUST(mockLockCount == 1 && mockLockedId == 1);
    MUST(mockRequested == 0xC123);
    MUST(mockFileContentRequests == 0); /* Copy only records descriptor, no content yet. */

    response.common.msgFlags = CB_RESPONSE_OK;
    response.common.dataLen = (UINT32)wireBuilder.descriptorPayload.length;
    response.requestedFormatData = wireBuilder.descriptorPayload.bytes;
    MUST(mr_client_data_response(&channel, &response) == CHANNEL_RC_OK);
    MUST(mockFileContentRequests == 0);
    MUST(mr_clipboard_pasteboard_has_remote_file_marker(remoteBoard));

    /* Polling must not trigger our own lazy file provider or echo back. */
    mr_clipboard_poll();
    MUST(mockFileContentRequests == 0);

    /* Paste pulls bytes on demand into temp cache and unlocks remote clipDataId. */
    NSArray<NSURL *> *pastedURLs = [remoteBoard readObjectsForClasses:@[[NSURL class]]
                                                              options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    MUST(pastedURLs.count == 1);
    MUST(mockFileContentRequests == 1);
    MUST(mockUnlockCount == 1 && mockUnlockedId == 1);
    MUST([[NSData dataWithContentsOfURL:pastedURLs[0]] isEqualToData:mockRemoteSourceFile]);

    /* A fresh copy and paste on the same channel uses a different request ID. */
    UINT32 firstStreamId = mockFileContentStreamId;
    MUST(mr_client_format_list(&channel, &remoteList) == CHANNEL_RC_OK);
    MUST(mr_client_data_response(&channel, &response) == CHANNEL_RC_OK);
    MUST(mockFileContentRequests == 1);
    pastedURLs = [remoteBoard readObjectsForClasses:@[[NSURL class]]
                                            options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    MUST(pastedURLs.count == 1);
    MUST(mockFileContentRequests == 2 && mockFileContentStreamId != firstStreamId);
    MUST([[NSData dataWithContentsOfURL:pastedURLs[0]] isEqualToData:mockRemoteSourceFile]);

    /* Mac -> Windows local file copy (with Finder's companion filename string
       and icon image) must advertise ONLY file formats so Windows apps never
       fall back to pasting just the filename text. */
    [remoteBoard clearContents];
    NSPasteboardItem *finderItem = [NSPasteboardItem new];
    [finderItem setString:[[NSURL fileURLWithPath:srcPath] fileReferenceURL].absoluteString
                  forType:NSPasteboardTypeFileURL];
    [finderItem setString:@"report.txt" forType:NSPasteboardTypeString];
    [finderItem setData:png forType:NSPasteboardTypePNG];
    MUST([remoteBoard writeObjects:@[finderItem]]);
    mr_clipboard_poll();
    MUST(session.fileSnapshot != nil && session.fileSnapshot.count == 1);
    MUST(session.snapshot == nil && session.imageSnapshot == nil);
    BOOL offeredFileGroup = NO, offeredFileContents = NO, offeredDropEffect = NO;
    BOOL offeredTextOrImage = NO;
    for (UINT32 i = 0; i < mockOfferedCount; i++) {
        if (mockOffered[i] == MR_CLIPBOARD_FILEGROUP_FORMAT) offeredFileGroup = YES;
        if (mockOffered[i] == MR_CLIPBOARD_FILECONTENTS_FORMAT) offeredFileContents = YES;
        if (mockOffered[i] == MR_CLIPBOARD_DROPEFFECT_FORMAT) offeredDropEffect = YES;
        if (mockOffered[i] == CF_UNICODETEXT || mockOffered[i] == CF_DIB ||
            mockOffered[i] == MR_CLIPBOARD_PNG_FORMAT)
            offeredTextOrImage = YES;
    }
    MUST(offeredFileGroup && offeredFileContents && offeredDropEffect);
    MUST(!offeredTextOrImage);

    CLIPRDR_LOCK_CLIPBOARD_DATA clientLock = {0};
    clientLock.clipDataId = 7;
    MUST(mr_client_lock_clipboard_data(&channel, &clientLock) == CHANNEL_RC_OK);

    req.requestedFormatId = MR_CLIPBOARD_FILEGROUP_FORMAT;
    MUST(mr_client_data_request(&channel, &req) == CHANNEL_RC_OK);
    MUST(mockWire.length == wireBuilder.descriptorPayload.length);

    req.requestedFormatId = MR_CLIPBOARD_DROPEFFECT_FORMAT;
    MUST(mr_client_data_request(&channel, &req) == CHANNEL_RC_OK);
    MUST(mockWire.length == 4 && ((const uint8_t *)mockWire.bytes)[0] == 1);

    /* A normal paste can finish the locked selection after the user copies again. */
    NSString *nextPath = [tmpRoot stringByAppendingPathComponent:@"next.txt"];
    NSData *nextCopy = [@"next copy" dataUsingEncoding:NSUTF8StringEncoding];
    MUST([nextCopy writeToFile:nextPath atomically:YES]);
    [remoteBoard clearContents];
    MUST([remoteBoard writeObjects:@[[NSURL fileURLWithPath:nextPath]]]);
    mr_clipboard_poll();

    CLIPRDR_FILE_CONTENTS_REQUEST fcReq = {0};
    fcReq.streamId = 10;
    fcReq.listIndex = 0;
    fcReq.dwFlags = FILECONTENTS_SIZE;
    fcReq.cbRequested = 8;
    fcReq.haveClipDataId = TRUE;
    fcReq.clipDataId = 7;
    MUST(mr_client_file_contents_request(&channel, &fcReq) == CHANNEL_RC_OK);
    MUST(mockFileContentResponseFlags == CB_RESPONSE_OK);
    uint64_t servedSize = 0;
    MUST(mr_clipboard_decode_u64_le(mockFileContentResponseData.bytes,
                                    mockFileContentResponseData.length, &servedSize));
    MUST(servedSize == mockRemoteSourceFile.length);

    fcReq.streamId = 11;
    fcReq.dwFlags = FILECONTENTS_RANGE;
    fcReq.nPositionLow = 0;
    fcReq.nPositionHigh = 0;
    fcReq.cbRequested = 1024;
    MUST(mr_client_file_contents_request(&channel, &fcReq) == CHANNEL_RC_OK);
    MUST(mockFileContentResponseFlags == CB_RESPONSE_OK);
    MUST([mockFileContentResponseData isEqualToData:mockRemoteSourceFile]);

    CLIPRDR_UNLOCK_CLIPBOARD_DATA clientUnlock = {0};
    clientUnlock.clipDataId = 7;
    MUST(mr_client_unlock_clipboard_data(&channel, &clientUnlock) == CHANNEL_RC_OK);

    fcReq.streamId = 12;
    fcReq.haveClipDataId = FALSE;
    MUST(mr_client_file_contents_request(&channel, &fcReq) == CHANNEL_RC_OK);
    MUST(mockFileContentResponseFlags == CB_RESPONSE_OK);
    MUST([mockFileContentResponseData isEqualToData:nextCopy]);

    /* Trailing zero padding misparsed as clipDataId=0 when no locks are held
       falls back cleanly to the current fileSnapshot. */
    fcReq.streamId = 13;
    fcReq.haveClipDataId = TRUE;
    fcReq.clipDataId = 0;
    MUST(mr_client_file_contents_request(&channel, &fcReq) == CHANNEL_RC_OK);
    MUST(mockFileContentResponseFlags == CB_RESPONSE_OK);
    MUST([mockFileContentResponseData isEqualToData:nextCopy]);

    /* Permission-denied local folder must NOT silently fall back to offering
       Finder's companion filename string as CF_UNICODETEXT. */
    if (geteuid() != 0) {
        NSString *deniedDir = [tmpRoot stringByAppendingPathComponent:@"no-read-dir"];
        MUST([fm createDirectoryAtPath:deniedDir withIntermediateDirectories:YES attributes:nil error:nil]);
        MUST(chmod(deniedDir.fileSystemRepresentation, 0000) == 0);
        mockOfferedCount = 0;
        [remoteBoard clearContents];
        NSPasteboardItem *deniedItem = [NSPasteboardItem new];
        [deniedItem setString:[NSURL fileURLWithPath:deniedDir].absoluteString
                      forType:NSPasteboardTypeFileURL];
        [deniedItem setString:@"no-read-dir" forType:NSPasteboardTypeString];
        MUST([remoteBoard writeObjects:@[deniedItem]]);
        mr_clipboard_poll();
        MUST(mockOfferedCount == 0);
        chmod(deniedDir.fileSystemRepresentation, 0700);
    }

    /* Single image file copied from Finder advertises file formats AND lazy PNG/DIB
       (still without CF_UNICODETEXT filename) so Windows chat apps (Teams/WeChat)
       can paste the image while Explorer still receives the original file. */
    NSString *imgPath = [tmpRoot stringByAppendingPathComponent:@"photo.png"];
    MUST([png writeToFile:imgPath atomically:YES]);
    [remoteBoard clearContents];
    NSPasteboardItem *imgFinderItem = [NSPasteboardItem new];
    [imgFinderItem setString:[[NSURL fileURLWithPath:imgPath] fileReferenceURL].absoluteString
                     forType:NSPasteboardTypeFileURL];
    [imgFinderItem setString:@"photo.png" forType:NSPasteboardTypeString];
    MUST([remoteBoard writeObjects:@[imgFinderItem]]);
    mr_clipboard_poll();
    MUST(session.fileSnapshot != nil && session.fileSnapshot.hasSingleImageFile);
    BOOL imgHasFileGroup = NO, imgHasPng = NO, imgHasDib = NO, imgHasText = NO;
    for (UINT32 i = 0; i < mockOfferedCount; i++) {
        if (mockOffered[i] == MR_CLIPBOARD_FILEGROUP_FORMAT) imgHasFileGroup = YES;
        if (mockOffered[i] == MR_CLIPBOARD_PNG_FORMAT) imgHasPng = YES;
        if (mockOffered[i] == CF_DIB) imgHasDib = YES;
        if (mockOffered[i] == CF_UNICODETEXT) imgHasText = YES;
    }
    MUST(imgHasFileGroup && imgHasPng && imgHasDib && !imgHasText);

    req.requestedFormatId = MR_CLIPBOARD_PNG_FORMAT;
    MUST(mr_client_data_request(&channel, &req) == CHANNEL_RC_OK);
    MUST([mockWire isEqualToData:png]);

    req.requestedFormatId = CF_DIB;
    MUST(mr_client_data_request(&channel, &req) == CHANNEL_RC_OK);
    MUST(mockWire.length > 40);

    mr_clipboard_cache_root_override = nil;
    [fm removeItemAtPath:tmpRoot error:nil];

    mr_clipboard_pasteboard=nil;
    [remoteBoard releaseGlobally];
    [mr_clipboard_sessions removeAllObjects];

    MUST(mr_clipboard_decode_unicode((const uint8_t*)"\x00",1)==nil);
    puts("PASS: native LF, Windows CRLF, image round-trip, mixed formats, immutable snapshots and bidirectional files");
 }
 return 0;
}

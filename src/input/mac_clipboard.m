#import "mac_clipboard.h"
#import "clipboard_files.h"
#import "clipboard_formats.h"

#import <AppKit/AppKit.h>
#import <freerdp/server/cliprdr.h>
#import <winpr/user.h>
#import <dispatch/dispatch.h>
#include <strings.h>

#define MR_CLIPBOARD_PNG_FORMAT 0xC001U
#define MR_CLIPBOARD_FILEGROUP_FORMAT 0xC002U
#define MR_CLIPBOARD_FILECONTENTS_FORMAT 0xC003U
#define MR_CLIPBOARD_DROPEFFECT_FORMAT 0xC004U
#define MR_CLIPBOARD_MAX_LOCKED_FILE_SETS 8U

typedef struct {
    UINT32 text;
    UINT32 image;
    UINT32 fileGroup;
} MRClipboardFormats;

@interface MRClipboardSession : NSObject
@property(nonatomic, assign) CliprdrServerContext *channel;
@property(nonatomic, strong) NSLock *channelLock;
@property(nonatomic, assign) BOOL closing;
@property(nonatomic, assign) BOOL ready;
@property(nonatomic, assign) NSInteger lastChange;
@property(nonatomic, copy) NSString *snapshot;
@property(nonatomic, strong) NSData *imageSnapshot;
@property(nonatomic, strong) MRClipboardLocalFileSet *fileSnapshot;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, MRClipboardLocalFileSet *> *lockedLocalFiles;
@property(nonatomic, strong) NSMutableArray<NSNumber *> *lockedLocalOrder;
@property(nonatomic, strong) MRClipboardRemoteFileBatch *remoteFileBatch;
@property(nonatomic, assign) UINT32 nextClipDataId;
@property(nonatomic, assign) BOOL pendingFileLockActive;
@property(nonatomic, assign) UINT32 pendingFileLockId;
@property(nonatomic, assign) UINT32 pendingRemoteFileFormatId;
@property(nonatomic, assign) UINT32 pendingRemoteFormat;
@property(nonatomic, assign) MRClipboardFormats remoteFormats;
@property(nonatomic, assign) BOOL discardResponse;
@property(nonatomic, assign) NSInteger remoteOfferChange;
@property(nonatomic, assign) uint64_t remoteRevision;
@property(nonatomic, copy) NSString *receivedText;
@end

@implementation MRClipboardSession
- (instancetype)init
{
    self = [super init];
    if (self) {
        _channelLock = [NSLock new];
        _lockedLocalFiles = [NSMutableDictionary dictionary];
        _lockedLocalOrder = [NSMutableArray array];
        _nextClipDataId = 1;
        _lastChange = -1;
    }
    return self;
}
@end

static NSRecursiveLock *mr_clipboard_lock;
static NSMutableDictionary<NSValue *, MRClipboardSession *> *mr_clipboard_sessions;
static dispatch_source_t mr_clipboard_timer;
static NSInteger mr_clipboard_last_seen = -1;
static NSPasteboard *mr_clipboard_pasteboard;
static NSString *mr_clipboard_cache_root_override;

static NSPasteboard *mr_board(void)
{
    return mr_clipboard_pasteboard ?: NSPasteboard.generalPasteboard;
}

static NSString *mr_cache_root(void)
{
    return mr_clipboard_cache_root_override ?: mr_clipboard_default_cache_root();
}

static UINT mr_send_server_unlock(MRClipboardSession *session, UINT32 clipDataId)
{
    if (!session)
        return CHANNEL_RC_OK;
    [session.channelLock lock];
    CliprdrServerContext *ch = session.closing ? NULL : session.channel;
    UINT rc = CHANNEL_RC_OK;
    if (ch && ch->ServerUnlockClipboardData) {
        CLIPRDR_UNLOCK_CLIPBOARD_DATA unlock = {0};
        unlock.common.msgType = CB_UNLOCK_CLIPDATA;
        unlock.common.dataLen = 4;
        unlock.clipDataId = clipDataId;
        rc = ch->ServerUnlockClipboardData(ch, &unlock);
    }
    [session.channelLock unlock];
    return rc;
}

static UINT mr_send_server_lock(MRClipboardSession *session, UINT32 clipDataId)
{
    if (!session)
        return CHANNEL_RC_OK;
    [session.channelLock lock];
    CliprdrServerContext *ch = session.closing ? NULL : session.channel;
    UINT rc = CHANNEL_RC_OK;
    if (ch && ch->ServerLockClipboardData) {
        CLIPRDR_LOCK_CLIPBOARD_DATA lockMsg = {0};
        lockMsg.common.msgType = CB_LOCK_CLIPDATA;
        lockMsg.common.dataLen = 4;
        lockMsg.clipDataId = clipDataId;
        rc = ch->ServerLockClipboardData(ch, &lockMsg);
    }
    [session.channelLock unlock];
    return rc;
}

static BOOL mr_send_server_file_contents_request(MRClipboardSession *session,
                                                 uint32_t streamId,
                                                 uint32_t listIndex,
                                                 uint32_t dwFlags,
                                                 uint64_t offset,
                                                 uint32_t cbRequested,
                                                 BOOL haveClipDataId,
                                                 uint32_t clipDataId)
{
    if (!session)
        return NO;
    [session.channelLock lock];
    CliprdrServerContext *ch = session.closing ? NULL : session.channel;
    UINT rc = ERROR_INTERNAL_ERROR;
    if (ch && ch->ServerFileContentsRequest) {
        CLIPRDR_FILE_CONTENTS_REQUEST req = {0};
        req.common.msgType = CB_FILECONTENTS_REQUEST;
        req.streamId = streamId;
        req.listIndex = listIndex;
        req.dwFlags = dwFlags;
        req.nPositionLow = (UINT32)(offset & 0xFFFFFFFFULL);
        req.nPositionHigh = (UINT32)(offset >> 32);
        req.cbRequested = cbRequested;
        req.haveClipDataId = haveClipDataId ? TRUE : FALSE;
        req.clipDataId = clipDataId;
        rc = ch->ServerFileContentsRequest(ch, &req);
    }
    [session.channelLock unlock];
    return rc == CHANNEL_RC_OK;
}

static void mr_clipboard_offer_all(MRClipboardSession *session,
                                   NSString *text,
                                   NSData *png,
                                   MRClipboardLocalFileSet *files)
{
    if (!session.ready)
        return;

    CLIPRDR_FORMAT formats[6] = {0};
    UINT32 count = 0;
    BOOL offerFiles = (files != nil && files.count > 0 &&
                       session.channel && session.channel->streamFileClipEnabled);
    if (offerFiles) {
        /* Do not advertise Finder's companion filename string or file icon;
         * Windows apps would prefer CF_UNICODETEXT and paste only the filename.
         * For a single image file, also advertise PNG/DIB (loaded lazily on
         * demand) so Windows chat apps (Teams/WeChat) can paste the image while
         * Explorer still receives the original file via FileGroupDescriptorW. */
        formats[count].formatId = MR_CLIPBOARD_FILEGROUP_FORMAT;
        formats[count++].formatName = (char *)MR_CLIPBOARD_FORMAT_NAME_FILEGROUPW;
        formats[count].formatId = MR_CLIPBOARD_FILECONTENTS_FORMAT;
        formats[count++].formatName = (char *)MR_CLIPBOARD_FORMAT_NAME_FILECONTENTS;
        formats[count].formatId = MR_CLIPBOARD_DROPEFFECT_FORMAT;
        formats[count++].formatName = (char *)MR_CLIPBOARD_FORMAT_NAME_DROPEFFECT;
        if (files.hasSingleImageFile) {
            formats[count++].formatId = CF_DIB;
            formats[count].formatId = MR_CLIPBOARD_PNG_FORMAT;
            formats[count++].formatName = (char *)"PNG";
        }
    } else {
        if (text) {
            formats[count++].formatId = CF_UNICODETEXT;
        }
        if (png) {
            formats[count++].formatId = CF_DIB;
            formats[count].formatId = MR_CLIPBOARD_PNG_FORMAT;
            formats[count++].formatName = (char *)"PNG";
        }
    }

    CLIPRDR_FORMAT_LIST list = {0};
    list.common.msgType = CB_FORMAT_LIST;
    list.numFormats = count;
    list.formats = count ? formats : NULL;

    session.snapshot = offerFiles ? nil : [text copy];
    session.imageSnapshot = offerFiles ? nil : png;
    session.fileSnapshot = offerFiles ? files : nil;

    [session.channelLock lock];
    CliprdrServerContext *ch = session.closing ? NULL : session.channel;
    UINT rc = CHANNEL_RC_OK;
    if (ch && ch->ServerFormatList)
        rc = ch->ServerFormatList(ch, &list);
    [session.channelLock unlock];

    if (rc != CHANNEL_RC_OK)
        fprintf(stderr, "MacRemote clipboard: send format list failed (%u)\n", rc);
}

static void mr_clipboard_sync_local(MRClipboardSession *initial)
{
    [mr_clipboard_lock lock];
    if (!mr_clipboard_sessions.count || initial.closing) {
        [mr_clipboard_lock unlock];
        return;
    }
    NSPasteboard *pb = mr_board();
    NSInteger change = pb.changeCount;
    if (!initial && mr_clipboard_last_seen == change) {
        [mr_clipboard_lock unlock];
        return;
    }
    NSMutableArray<MRClipboardSession *> *targets = [NSMutableArray array];
    NSArray<MRClipboardSession *> *sessions = initial ? @[initial] : mr_clipboard_sessions.allValues;
    BOOL needFiles = NO, needFallback = NO;
    for (MRClipboardSession *session in sessions) {
        if (!session.ready || session.closing || session.lastChange == change)
            continue;
        [targets addObject:session];
        if (session.channel && session.channel->streamFileClipEnabled)
            needFiles = YES;
        else
            needFallback = YES;
    }
    if (!initial && !targets.count)
        mr_clipboard_last_seen = change;
    [mr_clipboard_lock unlock];

    // File providers and image conversion can block. Keep the target objects
    // alive but never access a channel while outside the session lock.
    if (!needFiles && !needFallback)
        return;
    BOOL marker = mr_clipboard_pasteboard_has_remote_file_marker(pb);
    BOOL permissionDenied = NO;
    MRClipboardLocalFileSet *files = !marker && needFiles
        ? [MRClipboardLocalFileSet fileSetFromPasteboard:pb
                                                maxItems:MR_CLIPBOARD_FILE_MAX_ITEMS
                                        permissionDenied:&permissionDenied]
        : nil;
    NSString *text = nil;
    NSData *png = nil;
    if (!marker && !permissionDenied && (!files.count || needFallback)) {
        text = [pb stringForType:NSPasteboardTypeString];
        png = mr_clipboard_png_from_pasteboard(pb);
    }

    NSMutableArray<MRClipboardRemoteFileBatch *> *batchesToCancel = [NSMutableArray array];
    [mr_clipboard_lock lock];
    if (pb.changeCount != change) {
        [mr_clipboard_lock unlock];
        return;
    }
    if (!initial)
        mr_clipboard_last_seen = change;
    for (MRClipboardSession *session in targets) {
        if (!session.ready || session.closing || session.lastChange == change)
            continue;
        session.lastChange = change;
        if (marker || (session.pendingRemoteFormat && session.remoteOfferChange == change))
            continue;
        if (permissionDenied && !files.count)
            continue;
        if (session.remoteFileBatch) {
            [batchesToCancel addObject:session.remoteFileBatch];
            session.remoteFileBatch = nil;
        }
        mr_clipboard_offer_all(session, text, png, files);
    }
    [mr_clipboard_lock unlock];

    for (MRClipboardRemoteFileBatch *batch in batchesToCancel) {
        [batch cancel];
    }
}

static void mr_clipboard_poll(void)
{
    mr_clipboard_sync_local(nil);
}

static void mr_clipboard_begin_polling(void)
{
    if (mr_clipboard_timer)
        return;
    dispatch_queue_t queue = dispatch_queue_create("dev.macremote.clipboard", DISPATCH_QUEUE_SERIAL);
    mr_clipboard_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(mr_clipboard_timer,
                              dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC),
                              250 * NSEC_PER_MSEC,
                              50 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(mr_clipboard_timer, ^{
        @autoreleasepool {
            mr_clipboard_poll();
        }
    });
    dispatch_resume(mr_clipboard_timer);
}

static MRClipboardSession *mr_session(CliprdrServerContext *channel)
{
    return (__bridge MRClipboardSession *)channel->custom;
}

static UINT mr_client_capabilities(CliprdrServerContext *channel,
                                   const CLIPRDR_CAPABILITIES *caps)
{
    @autoreleasepool {
        (void)caps;
        MRClipboardSession *session = mr_session(channel);
        [mr_clipboard_lock lock];
        if (session && !session.closing) {
            session.lastChange = -1;
            session.ready = YES;
        }
        [mr_clipboard_lock unlock];
        if (session)
            mr_clipboard_sync_local(session);
        return CHANNEL_RC_OK;
    }
}

// CLIPRDR responses carry no format ID. Keep one request in flight and retain
// only the latest offer while waiting for a superseded response to drain.
static UINT mr_request_next_format(MRClipboardSession *session)
{
    MRClipboardFormats formats = session.remoteFormats;
    UINT32 format = 0;
    BOOL isFileGroup = NO;

    if (formats.fileGroup) {
        format = formats.fileGroup;
        formats.fileGroup = 0;
        formats.text = 0;
        formats.image = 0;
        isFileGroup = YES;
    } else if (formats.text) {
        format = formats.text;
        formats.text = 0;
    } else {
        format = formats.image;
        formats.image = 0;
    }
    if (!format)
        return CHANNEL_RC_OK;

    session.remoteFormats = formats;
    session.pendingRemoteFormat = format;
    session.pendingRemoteFileFormatId = isFileGroup ? format : 0;

    if (isFileGroup && session.channel && session.channel->canLockClipData &&
        session.channel->ServerLockClipboardData) {
        UINT32 lockId = session.nextClipDataId++;
        if (session.nextClipDataId == 0)
            session.nextClipDataId = 1;
        if (mr_send_server_lock(session, lockId) == CHANNEL_RC_OK) {
            session.pendingFileLockActive = YES;
            session.pendingFileLockId = lockId;
        }
    }

    CLIPRDR_FORMAT_DATA_REQUEST request = {0};
    request.common.msgType = CB_FORMAT_DATA_REQUEST;
    request.requestedFormatId = format;

    [session.channelLock lock];
    CliprdrServerContext *ch = session.closing ? NULL : session.channel;
    UINT rc = CHANNEL_RC_OK;
    if (ch && ch->ServerFormatDataRequest)
        rc = ch->ServerFormatDataRequest(ch, &request);
    [session.channelLock unlock];
    return rc;
}

static UINT mr_client_format_list(CliprdrServerContext *channel,
                                  const CLIPRDR_FORMAT_LIST *list)
{
    @autoreleasepool {
        CLIPRDR_FORMAT_LIST_RESPONSE response = {0};
        response.common.msgType = CB_FORMAT_LIST_RESPONSE;
        response.common.msgFlags = CB_RESPONSE_OK;
        UINT rc = channel->ServerFormatListResponse(channel, &response);
        if (rc != CHANNEL_RC_OK)
            return rc;

        UINT32 png = 0, dib = 0, text = 0, fileGroup = 0;
        for (UINT32 i = 0; i < list->numFormats; i++) {
            const CLIPRDR_FORMAT *format = &list->formats[i];
            if (format->formatId == CF_UNICODETEXT)
                text = format->formatId;
            if (format->formatId == CF_DIB)
                dib = format->formatId;
            if (format->formatName && strcasecmp(format->formatName, "PNG") == 0)
                png = format->formatId;
            if (format->formatName &&
                strcasecmp(format->formatName, MR_CLIPBOARD_FORMAT_NAME_FILEGROUPW) == 0)
                fileGroup = format->formatId;
        }
        if (!channel->streamFileClipEnabled)
            fileGroup = 0;

        MRClipboardSession *session = mr_session(channel);
        MRClipboardRemoteFileBatch *oldBatch = nil;
        BOOL unlockPending = NO;
        UINT32 oldPendingLockId = 0;

        [mr_clipboard_lock lock];
        if (!session.closing) {
            session.remoteRevision++;
            oldBatch = session.remoteFileBatch;
            session.remoteFileBatch = nil;
            if (session.pendingFileLockActive) {
                unlockPending = YES;
                oldPendingLockId = session.pendingFileLockId;
                session.pendingFileLockActive = NO;
                session.pendingFileLockId = 0;
            }

            session.remoteFormats = (MRClipboardFormats){
                text,
                png ? png : dib,
                fileGroup,
            };
            session.remoteOfferChange = mr_board().changeCount;
            // A recognized remote offer supersedes the current local copy for
            // this peer, including while its response is being decoded off-lock.
            if (text || png || dib || fileGroup)
                session.lastChange = session.remoteOfferChange;
            session.receivedText = nil;
            session.discardResponse = session.pendingRemoteFormat != 0;
            if (!session.discardResponse)
                rc = mr_request_next_format(session);
        }
        [mr_clipboard_lock unlock];

        if (oldBatch)
            [oldBatch cancel];
        if (unlockPending)
            (void)mr_send_server_unlock(session, oldPendingLockId);

        return rc;
    }
}

static void mr_commit_remote_clipboard(MRClipboardSession *session,
                                       uint64_t revision,
                                       NSInteger offerChange,
                                       NSString *text,
                                       NSData *png)
{
    NSPasteboard *board = mr_board();
    if ((!text && !png) || board.changeCount != offerChange)
        return;

    // Compare outside the lock and never resolve a lazy file provider here.
    BOOL identical = NO;
    if (!mr_clipboard_pasteboard_has_remote_file_marker(board)) {
        NSString *existingText = [board stringForType:NSPasteboardTypeString];
        if (text == existingText || [text isEqualToString:existingText]) {
            NSData *existingPNG = mr_clipboard_png_from_pasteboard(board);
            identical = png == existingPNG || [png isEqualToData:existingPNG];
        }
    }
    [mr_clipboard_lock lock];
    if (session.closing || session.remoteRevision != revision || board.changeCount != offerChange) {
        [mr_clipboard_lock unlock];
        return;
    }
    if (!identical) {
        [board clearContents];
        if (text)
            [board setString:text forType:NSPasteboardTypeString];
        if (png)
            [board setData:png forType:NSPasteboardTypePNG];
    }

    NSInteger change = board.changeCount;
    mr_clipboard_last_seen = change;
    session.lastChange = change;
    for (MRClipboardSession *other in mr_clipboard_sessions.allValues) {
        if (other == session)
            continue;
        other.lastChange = change;
        mr_clipboard_offer_all(other, text, png, nil);
    }
    [mr_clipboard_lock unlock];
}

static void mr_commit_remote_file_descriptor(MRClipboardSession *session,
                                             const BYTE *data,
                                             size_t length,
                                             BOOL haveLock,
                                             UINT32 lockId)
{
    NSPasteboard *board = mr_board();
    if (!data || length < 4 || board.changeCount != session.remoteOfferChange) {
        if (haveLock)
            (void)mr_send_server_unlock(session, lockId);
        return;
    }

    __weak MRClipboardSession *weakSession = session;
    MRClipboardFilePolicy policy = mr_clipboard_file_default_policy();
    MRClipboardRemoteFileBatch *batch = [MRClipboardRemoteFileBatch
        batchWithDescriptorBytes:data
                          length:length
                          policy:policy
                       cacheRoot:mr_cache_root()
                  haveClipDataId:haveLock
                      clipDataId:lockId
                     sendRequest:^BOOL(uint32_t streamId,
                                       uint32_t listIndex,
                                       uint32_t dwFlags,
                                       uint64_t offset,
                                       uint32_t cbRequested,
                                       BOOL haveClip,
                                       uint32_t clipId) {
                         MRClipboardSession *strong = weakSession;
                         if (!strong)
                             return NO;
                         return mr_send_server_file_contents_request(strong,
                                                                     streamId,
                                                                     listIndex,
                                                                     dwFlags,
                                                                     offset,
                                                                     cbRequested,
                                                                     haveClip,
                                                                     clipId);
                     }
                  unlockClipData:^(uint32_t clipId) {
                      MRClipboardSession *strong = weakSession;
                      if (strong)
                          (void)mr_send_server_unlock(strong, clipId);
                  }];

    if (!batch) {
        if (haveLock)
            (void)mr_send_server_unlock(session, lockId);
        return;
    }

    if (board.changeCount != session.remoteOfferChange) {
        [batch cancel];
        return;
    }

    session.remoteFileBatch = batch;
    NSInteger change = board.changeCount;
    if (![batch writeLazyItemsToPasteboard:board outChangeCount:&change]) {
        session.remoteFileBatch = nil;
        [batch cancel];
        return;
    }

    mr_clipboard_last_seen = change;
    session.lastChange = change;
    for (MRClipboardSession *other in mr_clipboard_sessions.allValues) {
        if (other == session)
            continue;
        other.lastChange = change;
    }
}

static UINT mr_client_data_response(CliprdrServerContext *channel,
                                    const CLIPRDR_FORMAT_DATA_RESPONSE *response)
{
    @autoreleasepool {
        MRClipboardSession *session = mr_session(channel);
        [mr_clipboard_lock lock];
        UINT rc = CHANNEL_RC_OK;
        UINT32 format = session.pendingRemoteFormat;
        UINT32 fileFormat = session.pendingRemoteFileFormatId;
        if (session.closing || !format) {
            [mr_clipboard_lock unlock];
            return rc;
        }

        session.pendingRemoteFormat = 0;
        session.pendingRemoteFileFormatId = 0;

        if (session.discardResponse) {
            session.discardResponse = NO;
            rc = mr_request_next_format(session);
            [mr_clipboard_lock unlock];
            return rc;
        }

        if (fileFormat && format == fileFormat) {
            BOOL haveLock = session.pendingFileLockActive;
            UINT32 lockId = session.pendingFileLockId;
            session.pendingFileLockActive = NO;
            session.pendingFileLockId = 0;

            if ((response->common.msgFlags & CB_RESPONSE_OK) && response->requestedFormatData) {
                mr_commit_remote_file_descriptor(session,
                                                 response->requestedFormatData,
                                                 response->common.dataLen,
                                                 haveLock,
                                                 lockId);
            } else if (haveLock) {
                (void)mr_send_server_unlock(session, lockId);
            }
            [mr_clipboard_lock unlock];
            return rc;
        }

        NSString *text = session.receivedText;
        const uint64_t revision = session.remoteRevision;
        [mr_clipboard_lock unlock];
        NSData *png = nil;
        if (response->common.msgFlags & CB_RESPONSE_OK) {
            const BYTE *data = response->requestedFormatData;
            size_t length = response->common.dataLen;
            if (format == CF_UNICODETEXT)
                text = mr_clipboard_decode_unicode(data, length);
            else if (format == CF_DIB)
                png = mr_clipboard_png_from_dib(data, length);
            else if (data) {
                NSData *encoded = [NSData dataWithBytes:data length:length];
                if ([NSBitmapImageRep imageRepWithData:encoded])
                    png = encoded;
            }
        }

        [mr_clipboard_lock lock];
        if (session.closing || session.remoteRevision != revision) {
            [mr_clipboard_lock unlock];
            return CHANNEL_RC_OK;
        }
        if (session.remoteFormats.image) {
            session.receivedText = text;
            rc = mr_request_next_format(session);
            [mr_clipboard_lock unlock];
        } else {
            session.receivedText = nil;
            const NSInteger change = session.remoteOfferChange;
            [mr_clipboard_lock unlock];
            mr_commit_remote_clipboard(session, revision, change, text, png);
        }
        return rc;
    }
}

static UINT mr_client_data_request(CliprdrServerContext *channel,
                                   const CLIPRDR_FORMAT_DATA_REQUEST *request)
{
    @autoreleasepool {
        MRClipboardSession *session = mr_session(channel);
        CLIPRDR_FORMAT_DATA_RESPONSE response = {0};
        response.common.msgType = CB_FORMAT_DATA_RESPONSE;
        NSData *payload = nil;
        NSString *text = nil;
        MRClipboardLocalFileSet *fileForImage = nil;
        BOOL wantImageDib = NO;
        [mr_clipboard_lock lock];
        if (!session.closing) {
            if (request->requestedFormatId == CF_UNICODETEXT) {
                text = session.snapshot;
            } else if (request->requestedFormatId == MR_CLIPBOARD_PNG_FORMAT) {
                payload = session.imageSnapshot;
                if (!payload && session.fileSnapshot.hasSingleImageFile)
                    fileForImage = session.fileSnapshot;
            } else if (request->requestedFormatId == CF_DIB) {
                if (session.imageSnapshot) {
                    payload = session.imageSnapshot;
                    wantImageDib = YES;
                } else if (session.fileSnapshot.hasSingleImageFile) {
                    fileForImage = session.fileSnapshot;
                    wantImageDib = YES;
                }
            } else if (request->requestedFormatId == MR_CLIPBOARD_FILEGROUP_FORMAT) {
                payload = session.fileSnapshot.descriptorPayload;
            } else if (request->requestedFormatId == MR_CLIPBOARD_DROPEFFECT_FORMAT &&
                       session.fileSnapshot) {
                payload = mr_clipboard_encode_drop_effect_copy();
            }
        }
        [mr_clipboard_lock unlock];
        if (text)
            payload = mr_clipboard_encode_unicode(text);
        if (fileForImage)
            payload = [fileForImage loadSingleImagePNGData];
        if (wantImageDib && payload)
            payload = mr_clipboard_dib_from_png(payload);
        if (payload && payload.length <= UINT32_MAX) {
            response.common.msgFlags = CB_RESPONSE_OK;
            response.common.dataLen = (UINT32)payload.length;
            response.requestedFormatData = payload.bytes;
        } else {
            response.common.msgFlags = CB_RESPONSE_FAIL;
        }
        [session.channelLock lock];
        CliprdrServerContext *ch = session.closing ? NULL : session.channel;
        UINT rc = CHANNEL_RC_OK;
        if (ch && ch->ServerFormatDataResponse)
            rc = ch->ServerFormatDataResponse(ch, &response);
        [session.channelLock unlock];
        return rc;
    }
}

static UINT mr_client_lock_clipboard_data(CliprdrServerContext *channel,
                                          const CLIPRDR_LOCK_CLIPBOARD_DATA *lockData)
{
    @autoreleasepool {
        MRClipboardSession *session = mr_session(channel);
        if (!session || !lockData)
            return CHANNEL_RC_OK;

        [mr_clipboard_lock lock];
        if (!session.closing && session.fileSnapshot) {
            NSNumber *key = @(lockData->clipDataId);
            if (!session.lockedLocalFiles[key]) {
                while (session.lockedLocalOrder.count >= MR_CLIPBOARD_MAX_LOCKED_FILE_SETS) {
                    NSNumber *oldest = session.lockedLocalOrder.firstObject;
                    [session.lockedLocalOrder removeObjectAtIndex:0];
                    [session.lockedLocalFiles removeObjectForKey:oldest];
                }
                [session.lockedLocalOrder addObject:key];
            }
            session.lockedLocalFiles[key] = session.fileSnapshot;
        }
        [mr_clipboard_lock unlock];
        return CHANNEL_RC_OK;
    }
}

static UINT mr_client_unlock_clipboard_data(CliprdrServerContext *channel,
                                            const CLIPRDR_UNLOCK_CLIPBOARD_DATA *unlockData)
{
    @autoreleasepool {
        MRClipboardSession *session = mr_session(channel);
        if (!session || !unlockData)
            return CHANNEL_RC_OK;

        [mr_clipboard_lock lock];
        NSNumber *key = @(unlockData->clipDataId);
        [session.lockedLocalFiles removeObjectForKey:key];
        [session.lockedLocalOrder removeObject:key];
        [mr_clipboard_lock unlock];
        return CHANNEL_RC_OK;
    }
}

static UINT mr_client_file_contents_request(CliprdrServerContext *channel,
                                            const CLIPRDR_FILE_CONTENTS_REQUEST *request)
{
    @autoreleasepool {
        MRClipboardSession *session = mr_session(channel);
        if (!session || !request)
            return CHANNEL_RC_OK;

        MRClipboardLocalFileSet *fileSet = nil;
        [mr_clipboard_lock lock];
        if (!session.closing) {
            if (request->haveClipDataId) {
                fileSet = session.lockedLocalFiles[@(request->clipDataId)];
                if (!fileSet && request->clipDataId == 0 && session.lockedLocalFiles.count == 0)
                    fileSet = session.fileSnapshot;
            } else {
                fileSet = session.fileSnapshot;
            }
        }
        [mr_clipboard_lock unlock];

        CLIPRDR_FILE_CONTENTS_RESPONSE response = {0};
        response.common.msgType = CB_FILECONTENTS_RESPONSE;
        response.streamId = request->streamId;

        NSData *payload = nil;
        BOOL ok = NO;

        if (fileSet) {
            if (request->dwFlags & FILECONTENTS_SIZE) {
                uint64_t fileSize = 0;
                if ([fileSet sizeForListIndex:request->listIndex outSize:&fileSize]) {
                    payload = mr_clipboard_encode_u64_le(fileSize);
                    ok = (payload != nil);
                }
            } else if (request->dwFlags & FILECONTENTS_RANGE) {
                uint64_t offset = ((uint64_t)request->nPositionHigh << 32) |
                                  (uint64_t)request->nPositionLow;
                BOOL readErr = NO;
                payload = [fileSet readRangeForListIndex:request->listIndex
                                                  offset:offset
                                                  length:request->cbRequested
                                                outError:&readErr];
                ok = (!readErr && payload != nil);
            }
        }

        if (ok && payload.length <= UINT32_MAX) {
            response.common.msgFlags = CB_RESPONSE_OK;
            response.cbRequested = (UINT32)payload.length;
            response.requestedData = payload.length ? payload.bytes : NULL;
            response.common.dataLen = 4 + response.cbRequested;
        } else {
            response.common.msgFlags = CB_RESPONSE_FAIL;
            response.cbRequested = 0;
            response.requestedData = NULL;
            response.common.dataLen = 4;
        }

        [session.channelLock lock];
        CliprdrServerContext *ch = session.closing ? NULL : session.channel;
        UINT rc = CHANNEL_RC_OK;
        if (ch && ch->ServerFileContentsResponse)
            rc = ch->ServerFileContentsResponse(ch, &response);
        [session.channelLock unlock];
        return rc;
    }
}

static UINT mr_client_file_contents_response(CliprdrServerContext *channel,
                                             const CLIPRDR_FILE_CONTENTS_RESPONSE *response)
{
    @autoreleasepool {
        MRClipboardSession *session = mr_session(channel);
        if (!session || !response)
            return CHANNEL_RC_OK;

        MRClipboardRemoteFileBatch *batch = nil;
        [mr_clipboard_lock lock];
        if (!session.closing)
            batch = session.remoteFileBatch;
        [mr_clipboard_lock unlock];

        if (batch) {
            BOOL ok = (response->common.msgFlags & CB_RESPONSE_OK) != 0;
            [batch handleFileContentsResponseForStreamId:response->streamId
                                                      ok:ok
                                                   bytes:response->requestedData
                                                  length:response->cbRequested];
        }
        return CHANNEL_RC_OK;
    }
}

UINT mr_clipboard_client_connect(rdpShadowClient *client)
{
    @autoreleasepool {
        if (!client || !client->vcm)
            return ERROR_INVALID_PARAMETER;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            mr_clipboard_lock = [NSRecursiveLock new];
            mr_clipboard_sessions = [NSMutableDictionary dictionary];
            NSString *root = mr_cache_root();
            MRClipboardFilePolicy policy = mr_clipboard_file_default_policy();
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                @autoreleasepool {
                    mr_clipboard_prune_cache(root, policy.cacheTTLSeconds, policy.cacheMaxBytes, nil);
                }
            });
        });

        CliprdrServerContext *channel = cliprdr_server_context_new(client->vcm);
        if (!channel)
            return ERROR_NOT_ENOUGH_MEMORY;

        channel->useLongFormatNames = TRUE;
        channel->streamFileClipEnabled = TRUE;
        channel->fileClipNoFilePaths = TRUE;
        channel->canLockClipData = TRUE;
        channel->hasHugeFileSupport = TRUE;

        MRClipboardSession *session = [MRClipboardSession new];
        session.channel = channel;
        channel->custom = (__bridge void *)session;
        channel->rdpcontext = &client->context;
        channel->ClientCapabilities = mr_client_capabilities;
        channel->ClientFormatList = mr_client_format_list;
        channel->ClientFormatDataResponse = mr_client_data_response;
        channel->ClientFormatDataRequest = mr_client_data_request;
        channel->ClientLockClipboardData = mr_client_lock_clipboard_data;
        channel->ClientUnlockClipboardData = mr_client_unlock_clipboard_data;
        channel->ClientFileContentsRequest = mr_client_file_contents_request;
        channel->ClientFileContentsResponse = mr_client_file_contents_response;

        [mr_clipboard_lock lock];
        mr_clipboard_sessions[[NSValue valueWithPointer:client]] = session;
        mr_clipboard_begin_polling();
        [mr_clipboard_lock unlock];

        UINT rc = channel->Start(channel);
        if (rc != CHANNEL_RC_OK) {
            [mr_clipboard_lock lock];
            session.closing = YES;
            [mr_clipboard_sessions removeObjectForKey:[NSValue valueWithPointer:client]];
            [mr_clipboard_lock unlock];
            [session.channelLock lock];
            session.channel = NULL;
            [session.channelLock unlock];
            cliprdr_server_context_free(channel);
            return rc;
        }
        fprintf(stdout, "MacRemote clipboard: cliprdr channel started\n");
        fflush(stdout);
        return CHANNEL_RC_OK;
    }
}

void mr_clipboard_client_disconnect(rdpShadowClient *client)
{
    if (!mr_clipboard_lock || !client)
        return;
    @autoreleasepool {
        MRClipboardRemoteFileBatch *batchToCancel = nil;
        [mr_clipboard_lock lock];
        NSValue *key = [NSValue valueWithPointer:client];
        MRClipboardSession *session = mr_clipboard_sessions[key];
        if (session) {
            session.closing = YES;
            batchToCancel = session.remoteFileBatch;
            session.remoteFileBatch = nil;
            [session.lockedLocalFiles removeAllObjects];
            [session.lockedLocalOrder removeAllObjects];
            [mr_clipboard_sessions removeObjectForKey:key];
        }
        [mr_clipboard_lock unlock];

        if (batchToCancel)
            [batchToCancel cancel];

        if (session) {
            [session.channelLock lock];
            CliprdrServerContext *ch = session.channel;
            session.channel = NULL;
            [session.channelLock unlock];
            if (ch) {
                ch->Stop(ch);
                cliprdr_server_context_free(ch);
            }
        }
    }
}

void mr_clipboard_shutdown(void)
{
    if (!mr_clipboard_lock)
        return;
    @autoreleasepool {
        [mr_clipboard_lock lock];
        NSArray *clients = [mr_clipboard_sessions.allKeys copy];
        [mr_clipboard_lock unlock];
        for (NSValue *key in clients)
            mr_clipboard_client_disconnect(key.pointerValue);
        [mr_clipboard_lock lock];
        if (mr_clipboard_timer) {
            dispatch_source_cancel(mr_clipboard_timer);
            mr_clipboard_timer = nil;
        }
        mr_clipboard_last_seen = -1;
        [mr_clipboard_lock unlock];
    }
}

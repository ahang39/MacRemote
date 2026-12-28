#import "rdp_client_clipboard.h"
#import "../input/clipboard_files.h"
#import "../input/clipboard_formats.h"

#import <AppKit/AppKit.h>
#import <dispatch/dispatch.h>
#import <pthread.h>
#import <stdlib.h>
#import <string.h>
#import <strings.h>

#import <winpr/clipboard.h>
#import <winpr/wtypes.h>

#define MR_CLIENT_CLIPBOARD_PNG_FORMAT 0xC001U
#define MR_CLIENT_CLIPBOARD_FILEGROUP_FORMAT 0xC002U
#define MR_CLIENT_CLIPBOARD_FILECONTENTS_FORMAT 0xC003U
#define MR_CLIENT_CLIPBOARD_DROPEFFECT_FORMAT 0xC004U
#define MR_CLIENT_CLIPBOARD_MAX_LOCKED_FILE_SETS 8U

typedef struct {
    uint32_t text;
    uint32_t image;
    uint32_t fileGroup;
} MRClientRemoteFormats;

@interface MRClientClipboardState : NSObject {
@public
    pthread_mutex_t stateLock;
    pthread_mutex_t channelLock;
    CliprdrClientContext *context;
    BOOL destroyed;
    BOOL monitorReady;
    BOOL serverUseLongFormatNames;
    BOOL serverStreamFileClipEnabled;
    BOOL serverCanLockClipData;
    NSInteger lastObservedChangeCount;
    BOOL preparingLocal; /* Main queue only. At most one directory scan or TIFF conversion. */
    uint64_t generation;

    uint32_t nextClipDataId;
    BOOL pendingFileLockActive;
    uint32_t pendingFileLockId;
    uint32_t pendingRequestFormat;
    uint32_t pendingRequestFileFormat;
    BOOL discardResponse;
    MRClientRemoteFormats remoteFormats;
    uint64_t remoteOfferGen;
    NSInteger remoteOfferChangeCount;
}
@property(nonatomic, copy) NSString *localTextSnapshot;
@property(nonatomic, strong) NSData *localPngSnapshot;
@property(nonatomic, strong) MRClipboardLocalFileSet *localFileSnapshot;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, MRClipboardLocalFileSet *> *lockedLocalFiles;
@property(nonatomic, strong) NSMutableArray<NSNumber *> *lockedLocalOrder;
@property(nonatomic, strong) MRClipboardRemoteFileBatch *remoteFileBatch;
@property(nonatomic, copy) NSString *receivedText;
@property(nonatomic, copy) NSString *cacheRoot;
@end

@implementation MRClientClipboardState

- (instancetype)init
{
    self = [super init];
    if (self) {
        pthread_mutex_init(&stateLock, NULL);
        pthread_mutex_init(&channelLock, NULL);
        lastObservedChangeCount = -1;
        nextClipDataId = 1;
        _lockedLocalFiles = [NSMutableDictionary dictionary];
        _lockedLocalOrder = [NSMutableArray array];
        _cacheRoot = mr_clipboard_default_cache_root();
    }
    return self;
}

- (void)dealloc
{
    pthread_mutex_destroy(&channelLock);
    pthread_mutex_destroy(&stateLock);
}

@end

struct MRClientClipboard {
    void *retainedState;
};

static MRClientClipboardState *state_from_clip(MRClientClipboard *clip)
{
    if (!clip || !clip->retainedState)
        return nil;
    return (__bridge MRClientClipboardState *)clip->retainedState;
}

static UINT send_client_capabilities(MRClientClipboardState *state,
                                     CliprdrClientContext *context)
{
    (void)state;
    CLIPRDR_GENERAL_CAPABILITY_SET general = {0};
    general.capabilitySetType = CB_CAPSTYPE_GENERAL;
    general.capabilitySetLength = CB_CAPSTYPE_GENERAL_LEN;
    general.version = CB_CAPS_VERSION_2;
    general.generalFlags = CB_USE_LONG_FORMAT_NAMES |
                           CB_STREAM_FILECLIP_ENABLED |
                           CB_FILECLIP_NO_FILE_PATHS |
                           CB_CAN_LOCK_CLIPDATA |
                           CB_HUGE_FILE_SUPPORT_ENABLED;

    CLIPRDR_CAPABILITIES caps = {0};
    caps.common.msgType = CB_CLIP_CAPS;
    caps.cCapabilitiesSets = 1;
    caps.capabilitySets = (CLIPRDR_CAPABILITY_SET *)&general;
    return context->ClientCapabilities(context, &caps);
}

static UINT send_client_lock(MRClientClipboardState *state, uint32_t clipDataId)
{
    pthread_mutex_lock(&state->channelLock);
    CliprdrClientContext *ctx = state->destroyed ? NULL : state->context;
    UINT rc = CHANNEL_RC_OK;
    if (ctx && ctx->ClientLockClipboardData) {
        CLIPRDR_LOCK_CLIPBOARD_DATA lockMsg = {0};
        lockMsg.common.msgType = CB_LOCK_CLIPDATA;
        lockMsg.common.dataLen = 4;
        lockMsg.clipDataId = clipDataId;
        rc = ctx->ClientLockClipboardData(ctx, &lockMsg);
    }
    pthread_mutex_unlock(&state->channelLock);
    return rc;
}

static UINT send_client_unlock(MRClientClipboardState *state, uint32_t clipDataId)
{
    pthread_mutex_lock(&state->channelLock);
    CliprdrClientContext *ctx = state->destroyed ? NULL : state->context;
    UINT rc = CHANNEL_RC_OK;
    if (ctx && ctx->ClientUnlockClipboardData) {
        CLIPRDR_UNLOCK_CLIPBOARD_DATA unlockMsg = {0};
        unlockMsg.common.msgType = CB_UNLOCK_CLIPDATA;
        unlockMsg.common.dataLen = 4;
        unlockMsg.clipDataId = clipDataId;
        rc = ctx->ClientUnlockClipboardData(ctx, &unlockMsg);
    }
    pthread_mutex_unlock(&state->channelLock);
    return rc;
}

static BOOL send_client_file_contents_request(MRClientClipboardState *state,
                                              uint32_t streamId,
                                              uint32_t listIndex,
                                              uint32_t dwFlags,
                                              uint64_t offset,
                                              uint32_t cbRequested,
                                              BOOL haveClipDataId,
                                              uint32_t clipDataId)
{
    pthread_mutex_lock(&state->channelLock);
    CliprdrClientContext *ctx = state->destroyed ? NULL : state->context;
    UINT rc = ERROR_INTERNAL_ERROR;
    if (ctx && ctx->ClientFileContentsRequest) {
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
        rc = ctx->ClientFileContentsRequest(ctx, &req);
    }
    pthread_mutex_unlock(&state->channelLock);
    return rc == CHANNEL_RC_OK;
}

static UINT send_client_format_list(MRClientClipboardState *state,
                                    uint64_t generation,
                                    BOOL hasText,
                                    BOOL hasImage,
                                    BOOL hasFiles,
                                    BOOL hasSingleImageFile)
{
    CLIPRDR_FORMAT formats[6];
    memset(formats, 0, sizeof(formats));
    UINT32 count = 0;

    pthread_mutex_lock(&state->stateLock);
    BOOL allowFiles = hasFiles && state->serverStreamFileClipEnabled && state->serverUseLongFormatNames;
    BOOL allowLongNames = state->serverUseLongFormatNames;
    pthread_mutex_unlock(&state->stateLock);

    if (allowFiles) {
        /* Avoid advertising Finder's companion filename text / icon alongside files.
         * For a single image file, also expose PNG/DIB lazily so remote chat apps
         * can paste the image while Explorer still receives the original file. */
        formats[count].formatId = MR_CLIENT_CLIPBOARD_FILEGROUP_FORMAT;
        formats[count++].formatName = (char *)MR_CLIPBOARD_FORMAT_NAME_FILEGROUPW;
        formats[count].formatId = MR_CLIENT_CLIPBOARD_FILECONTENTS_FORMAT;
        formats[count++].formatName = (char *)MR_CLIPBOARD_FORMAT_NAME_FILECONTENTS;
        formats[count].formatId = MR_CLIENT_CLIPBOARD_DROPEFFECT_FORMAT;
        formats[count++].formatName = (char *)MR_CLIPBOARD_FORMAT_NAME_DROPEFFECT;
        if (hasSingleImageFile) {
            formats[count++].formatId = CF_DIB;
            if (allowLongNames) {
                formats[count].formatId = MR_CLIENT_CLIPBOARD_PNG_FORMAT;
                formats[count++].formatName = (char *)"PNG";
            }
        }
    } else {
        if (hasText) {
            formats[count++].formatId = CF_UNICODETEXT;
        }
        if (hasImage) {
            formats[count++].formatId = CF_DIB;
            if (allowLongNames) {
                formats[count].formatId = MR_CLIENT_CLIPBOARD_PNG_FORMAT;
                formats[count++].formatName = (char *)"PNG";
            }
        }
    }

    CLIPRDR_FORMAT_LIST list = {0};
    list.common.msgType = CB_FORMAT_LIST;
    list.numFormats = count;
    list.formats = count > 0 ? formats : NULL;

    pthread_mutex_lock(&state->channelLock);
    pthread_mutex_lock(&state->stateLock);
    BOOL current = !state->destroyed && state->monitorReady && state->generation == generation;
    CliprdrClientContext *ctx = current ? state->context : NULL;
    pthread_mutex_unlock(&state->stateLock);
    UINT rc = CHANNEL_RC_OK;
    if (ctx && ctx->ClientFormatList)
        rc = ctx->ClientFormatList(ctx, &list);
    pthread_mutex_unlock(&state->channelLock);
    return rc;
}

static void publish_local_on_main(MRClientClipboardState *state, NSPasteboard *pb,
                                  NSInteger change, uint64_t generation,
                                  NSString *text, NSData *png, MRClipboardLocalFileSet *files)
{
    if (pb.changeCount != change)
        return;
    pthread_mutex_lock(&state->stateLock);
    BOOL valid = !state->destroyed && state->monitorReady && state->generation == generation;
    if (valid) {
        state.localTextSnapshot = text;
        state.localPngSnapshot = png;
        state.localFileSnapshot = files;
    }
    pthread_mutex_unlock(&state->stateLock);
    if (valid)
        (void)send_client_format_list(state, generation, text != nil, png != nil,
                                      files != nil, files.hasSingleImageFile);
}

static void sync_local_on_main(MRClientClipboardState *state, NSPasteboard *pb, BOOL forceOffer);

static void prepare_text_image_on_main(MRClientClipboardState *state, NSPasteboard *pb,
                                       NSInteger change, uint64_t generation)
{
    pthread_mutex_lock(&state->stateLock);
    BOOL valid = !state->destroyed && state->monitorReady && state->generation == generation;
    pthread_mutex_unlock(&state->stateLock);
    if (!valid || pb.changeCount != change)
        return;

    NSArray<NSPasteboardType> *types = pb.types;
    NSString *text = [types containsObject:NSPasteboardTypeString]
        ? [pb stringForType:NSPasteboardTypeString] : nil;
    if (!text.length)
        text = nil;
    NSData *png = [types containsObject:NSPasteboardTypePNG] ? [pb dataForType:NSPasteboardTypePNG] : nil;
    NSData *tiff = !png && [types containsObject:NSPasteboardTypeTIFF]
        ? [pb dataForType:NSPasteboardTypeTIFF] : nil;
    if (!tiff) {
        publish_local_on_main(state, pb, change, generation, text, png, nil);
        return;
    }
    state->preparingLocal = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSData *image = mr_clipboard_png_from_tiff(tiff);
            dispatch_async(dispatch_get_main_queue(), ^{
                state->preparingLocal = NO;
                publish_local_on_main(state, pb, change, generation, text, image, nil);
                sync_local_on_main(state, pb, NO);
            });
        }
    });
}

static void sync_local_on_main(MRClientClipboardState *state, NSPasteboard *pb, BOOL forceOffer)
{
    @autoreleasepool {
        pthread_mutex_lock(&state->stateLock);
        BOOL ready = (!state->destroyed && state->monitorReady);
        NSInteger lastObserved = state->lastObservedChangeCount;
        BOOL allowFiles = state->serverStreamFileClipEnabled && state->serverUseLongFormatNames;
        uint64_t previousGen = state->generation;
        pthread_mutex_unlock(&state->stateLock);
        if (!ready)
            return;

        if (!pb)
            pb = NSPasteboard.generalPasteboard;
        NSInteger currentCount = pb.changeCount;
        if (!forceOffer && currentCount == lastObserved)
            return;

        if (mr_clipboard_pasteboard_has_remote_file_marker(pb)) {
            pthread_mutex_lock(&state->stateLock);
            state->lastObservedChangeCount = currentCount;
            pthread_mutex_unlock(&state->stateLock);
            return;
        }

        NSArray<NSPasteboardType> *types = pb.types;
        BOOL scanFiles = allowFiles && [types containsObject:NSPasteboardTypeFileURL];
        BOOL convertImage = [types containsObject:NSPasteboardTypeTIFF];
        /* The active completion rechecks unobserved changes and reconnects.
         * Plain text can supersede a slow directory immediately. */
        if (state->preparingLocal && (scanFiles || convertImage))
            return;
        NSArray<NSURL *> *urls = scanFiles ? [MRClipboardLocalFileSet fileURLsFromPasteboard:pb] : nil;
        if (pb.changeCount != currentCount)
            return;

        MRClipboardRemoteFileBatch *batchToCancel = nil;
        pthread_mutex_lock(&state->stateLock);
        if (state->destroyed || !state->monitorReady || state->generation != previousGen) {
            pthread_mutex_unlock(&state->stateLock);
            return;
        }
        state->lastObservedChangeCount = currentCount;
        uint64_t generation = ++state->generation;
        if (!forceOffer && state.remoteFileBatch) {
            batchToCancel = state.remoteFileBatch;
            state.remoteFileBatch = nil;
        }
        pthread_mutex_unlock(&state->stateLock);

        if (batchToCancel)
            [batchToCancel cancel];

        if (!urls.count) {
            prepare_text_image_on_main(state, pb, currentCount, generation);
            return;
        }
        state->preparingLocal = YES;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                BOOL permissionDenied = NO;
                MRClipboardLocalFileSet *files =
                    [MRClipboardLocalFileSet fileSetFromFileURLs:urls
                                                        maxItems:MR_CLIPBOARD_FILE_MAX_ITEMS
                                                permissionDenied:&permissionDenied];
                dispatch_async(dispatch_get_main_queue(), ^{
                    state->preparingLocal = NO;
                    if (files)
                        publish_local_on_main(state, pb, currentCount, generation, nil, nil, files);
                    else if (!permissionDenied)
                        prepare_text_image_on_main(state, pb, currentCount, generation);
                    if (!state->preparingLocal)
                        sync_local_on_main(state, pb, NO);
                });
            }
        });
    }
}

static UINT request_next_remote_format(MRClientClipboardState *state)
{
    uint32_t format = 0;
    BOOL isFileGroup = NO;
    BOOL shouldLock = NO;
    uint32_t lockId = 0;

    pthread_mutex_lock(&state->stateLock);
    if (state->destroyed || state->generation != state->remoteOfferGen) {
        pthread_mutex_unlock(&state->stateLock);
        return CHANNEL_RC_OK;
    }

    MRClientRemoteFormats formats = state->remoteFormats;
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
    if (!format) {
        pthread_mutex_unlock(&state->stateLock);
        return CHANNEL_RC_OK;
    }

    state->remoteFormats = formats;
    state->pendingRequestFormat = format;
    state->pendingRequestFileFormat = isFileGroup ? format : 0;

    if (isFileGroup && state->serverCanLockClipData) {
        lockId = state->nextClipDataId++;
        if (state->nextClipDataId == 0)
            state->nextClipDataId = 1;
        shouldLock = YES;
    }
    pthread_mutex_unlock(&state->stateLock);

    if (shouldLock && send_client_lock(state, lockId) == CHANNEL_RC_OK) {
        pthread_mutex_lock(&state->stateLock);
        if (!state->destroyed && state->pendingRequestFileFormat == format) {
            state->pendingFileLockActive = YES;
            state->pendingFileLockId = lockId;
            shouldLock = NO;
        }
        pthread_mutex_unlock(&state->stateLock);
        if (shouldLock)
            (void)send_client_unlock(state, lockId);
    }

    CLIPRDR_FORMAT_DATA_REQUEST req = {0};
    req.common.msgType = CB_FORMAT_DATA_REQUEST;
    req.requestedFormatId = format;

    pthread_mutex_lock(&state->channelLock);
    CliprdrClientContext *ctx = state->destroyed ? NULL : state->context;
    UINT rc = CHANNEL_RC_OK;
    if (ctx && ctx->ClientFormatDataRequest)
        rc = ctx->ClientFormatDataRequest(ctx, &req);
    pthread_mutex_unlock(&state->channelLock);
    return rc;
}

static UINT on_server_capabilities(CliprdrClientContext *context,
                                   const CLIPRDR_CAPABILITIES *capabilities)
{
    @autoreleasepool {
        MRClientClipboard *clip = (MRClientClipboard *)context->custom;
        MRClientClipboardState *state = state_from_clip(clip);
        if (!state || !capabilities)
            return CHANNEL_RC_OK;

        const BYTE *ptr = (const BYTE *)capabilities->capabilitySets;
        size_t offset = 0;
        for (UINT32 i = 0; i < capabilities->cCapabilitiesSets && ptr; i++) {
            const CLIPRDR_CAPABILITY_SET *cap =
                (const CLIPRDR_CAPABILITY_SET *)(ptr + offset);
            if (cap->capabilitySetLength < sizeof(CLIPRDR_CAPABILITY_SET))
                break;
            if (cap->capabilitySetType == CB_CAPSTYPE_GENERAL &&
                cap->capabilitySetLength >= sizeof(CLIPRDR_GENERAL_CAPABILITY_SET)) {
                const CLIPRDR_GENERAL_CAPABILITY_SET *gen =
                    (const CLIPRDR_GENERAL_CAPABILITY_SET *)cap;
                pthread_mutex_lock(&state->stateLock);
                state->serverUseLongFormatNames =
                    (gen->generalFlags & CB_USE_LONG_FORMAT_NAMES) != 0;
                state->serverStreamFileClipEnabled =
                    (gen->generalFlags & CB_STREAM_FILECLIP_ENABLED) != 0;
                state->serverCanLockClipData =
                    (gen->generalFlags & CB_CAN_LOCK_CLIPDATA) != 0;
                pthread_mutex_unlock(&state->stateLock);
            }
            offset += cap->capabilitySetLength;
        }
        return CHANNEL_RC_OK;
    }
}

static UINT on_monitor_ready(CliprdrClientContext *context,
                             const CLIPRDR_MONITOR_READY *monitorReady)
{
    @autoreleasepool {
        (void)monitorReady;
        MRClientClipboard *clip = (MRClientClipboard *)context->custom;
        MRClientClipboardState *state = state_from_clip(clip);
        if (!state)
            return CHANNEL_RC_OK;

        UINT rc = send_client_capabilities(state, context);
        if (rc != CHANNEL_RC_OK)
            return rc;

        pthread_mutex_lock(&state->stateLock);
        BOOL attached = (!state->destroyed && state->context == context);
        uint64_t generation = state->generation;
        if (attached)
            state->monitorReady = YES;
        pthread_mutex_unlock(&state->stateLock);

        if (attached) {
            dispatch_async(dispatch_get_main_queue(), ^{
                pthread_mutex_lock(&state->stateLock);
                BOOL current = !state->destroyed && state->generation == generation;
                pthread_mutex_unlock(&state->stateLock);
                if (current)
                    sync_local_on_main(state, nil, YES);
            });
        }
        return CHANNEL_RC_OK;
    }
}

static UINT on_server_format_list(CliprdrClientContext *context,
                                  const CLIPRDR_FORMAT_LIST *formatList)
{
    @autoreleasepool {
        MRClientClipboard *clip = (MRClientClipboard *)context->custom;
        MRClientClipboardState *state = state_from_clip(clip);
        if (!state || !formatList)
            return CHANNEL_RC_OK;

        NSInteger offerChangeCount = NSPasteboard.generalPasteboard.changeCount;
        CLIPRDR_FORMAT_LIST_RESPONSE response = {0};
        response.common.msgType = CB_FORMAT_LIST_RESPONSE;
        response.common.msgFlags = CB_RESPONSE_OK;
        UINT rc = context->ClientFormatListResponse(context, &response);
        if (rc != CHANNEL_RC_OK)
            return rc;

        uint32_t text = 0, dib = 0, png = 0, fileGroup = 0;
        for (UINT32 i = 0; i < formatList->numFormats; i++) {
            const CLIPRDR_FORMAT *fmt = &formatList->formats[i];
            if (fmt->formatId == CF_UNICODETEXT)
                text = fmt->formatId;
            else if (fmt->formatId == CF_DIB)
                dib = fmt->formatId;
            if (fmt->formatName && strcasecmp(fmt->formatName, "PNG") == 0)
                png = fmt->formatId;
            if (fmt->formatName &&
                strcasecmp(fmt->formatName, MR_CLIPBOARD_FORMAT_NAME_FILEGROUPW) == 0)
                fileGroup = fmt->formatId;
        }

        MRClipboardRemoteFileBatch *oldBatch = nil;
        BOOL unlockPending = NO;
        uint32_t oldPendingLockId = 0;
        BOOL shouldRequest = NO;

        pthread_mutex_lock(&state->stateLock);
        if (!state->destroyed) {
            if (!state->serverStreamFileClipEnabled)
                fileGroup = 0;

            oldBatch = state.remoteFileBatch;
            state.remoteFileBatch = nil;
            if (state->pendingFileLockActive) {
                unlockPending = YES;
                oldPendingLockId = state->pendingFileLockId;
                state->pendingFileLockActive = NO;
                state->pendingFileLockId = 0;
            }

            state->generation++;
            state->remoteOfferGen = state->generation;
            state->remoteOfferChangeCount = offerChangeCount;
            state->remoteFormats = (MRClientRemoteFormats){
                text,
                png ? png : dib,
                fileGroup,
            };
            state.receivedText = nil;
            state->discardResponse = (state->pendingRequestFormat != 0);
            shouldRequest = !state->discardResponse;
        }
        pthread_mutex_unlock(&state->stateLock);

        if (oldBatch)
            [oldBatch cancel];
        if (unlockPending)
            (void)send_client_unlock(state, oldPendingLockId);

        if (shouldRequest)
            return request_next_remote_format(state);
        return CHANNEL_RC_OK;
    }
}

static UINT on_server_format_list_response(CliprdrClientContext *context,
                                           const CLIPRDR_FORMAT_LIST_RESPONSE *response)
{
    (void)context;
    (void)response;
    return CHANNEL_RC_OK;
}

static UINT on_server_format_data_request(CliprdrClientContext *context,
                                          const CLIPRDR_FORMAT_DATA_REQUEST *request)
{
    @autoreleasepool {
        MRClientClipboard *clip = (MRClientClipboard *)context->custom;
        MRClientClipboardState *state = state_from_clip(clip);
        if (!state || !request)
            return CHANNEL_RC_OK;

        NSData *payload = nil;
        NSString *textToEncode = nil;
        NSData *pngToEncode = nil;
        MRClipboardLocalFileSet *fileForImage = nil;
        BOOL wantImageDib = NO;
        uint32_t requested = request->requestedFormatId;

        pthread_mutex_lock(&state->stateLock);
        if (!state->destroyed) {
            BOOL servingFiles = (state.localFileSnapshot != nil &&
                                 state->serverStreamFileClipEnabled &&
                                 state->serverUseLongFormatNames);
            if (requested == CF_UNICODETEXT && !servingFiles && state.localTextSnapshot) {
                textToEncode = state.localTextSnapshot;
            } else if (requested == MR_CLIENT_CLIPBOARD_PNG_FORMAT) {
                if (servingFiles && state.localFileSnapshot.hasSingleImageFile)
                    fileForImage = state.localFileSnapshot;
                else if (!servingFiles)
                    payload = state.localPngSnapshot;
            } else if (requested == CF_DIB) {
                if (servingFiles && state.localFileSnapshot.hasSingleImageFile) {
                    fileForImage = state.localFileSnapshot;
                    wantImageDib = YES;
                } else if (!servingFiles && state.localPngSnapshot) {
                    pngToEncode = state.localPngSnapshot;
                }
            } else if (requested == MR_CLIENT_CLIPBOARD_FILEGROUP_FORMAT) {
                payload = state.localFileSnapshot.descriptorPayload;
            } else if (requested == MR_CLIENT_CLIPBOARD_DROPEFFECT_FORMAT &&
                       state.localFileSnapshot) {
                payload = mr_clipboard_encode_drop_effect_copy();
            }
        }
        pthread_mutex_unlock(&state->stateLock);
        if (textToEncode)
            payload = mr_clipboard_encode_unicode(textToEncode);
        if (pngToEncode)
            payload = mr_clipboard_dib_from_png(pngToEncode);
        if (!payload && fileForImage) {
            NSData *imgPng = [fileForImage loadSingleImagePNGData];
            payload = wantImageDib ? mr_clipboard_dib_from_png(imgPng) : imgPng;
        }

        CLIPRDR_FORMAT_DATA_RESPONSE resp = {0};
        resp.common.msgType = CB_FORMAT_DATA_RESPONSE;
        if (payload && payload.length > 0 && payload.length <= UINT32_MAX) {
            resp.common.msgFlags = CB_RESPONSE_OK;
            resp.common.dataLen = (UINT32)payload.length;
            resp.requestedFormatData = (const BYTE *)payload.bytes;
        } else {
            resp.common.msgFlags = CB_RESPONSE_FAIL;
            resp.common.dataLen = 0;
            resp.requestedFormatData = NULL;
        }

        pthread_mutex_lock(&state->channelLock);
        CliprdrClientContext *ctx = state->destroyed ? NULL : state->context;
        UINT rc = CHANNEL_RC_OK;
        if (ctx == context && ctx->ClientFormatDataResponse)
            rc = ctx->ClientFormatDataResponse(ctx, &resp);
        pthread_mutex_unlock(&state->channelLock);
        return rc;
    }
}

static UINT on_server_format_data_response(CliprdrClientContext *context,
                                           const CLIPRDR_FORMAT_DATA_RESPONSE *response)
{
    @autoreleasepool {
        MRClientClipboard *clip = (MRClientClipboard *)context->custom;
        MRClientClipboardState *state = state_from_clip(clip);
        if (!state || !response)
            return CHANNEL_RC_OK;

        pthread_mutex_lock(&state->stateLock);
        if (state->destroyed || state->pendingRequestFormat == 0) {
            pthread_mutex_unlock(&state->stateLock);
            return CHANNEL_RC_OK;
        }

        uint32_t format = state->pendingRequestFormat;
        uint32_t fileFormat = state->pendingRequestFileFormat;
        uint64_t offerGen = state->remoteOfferGen;
        NSInteger offerChangeCount = state->remoteOfferChangeCount;
        state->pendingRequestFormat = 0;
        state->pendingRequestFileFormat = 0;

        if (state->discardResponse) {
            state->discardResponse = NO;
            pthread_mutex_unlock(&state->stateLock);
            return request_next_remote_format(state);
        }

        if (fileFormat && format == fileFormat) {
            BOOL haveLock = state->pendingFileLockActive;
            uint32_t lockId = state->pendingFileLockId;
            state->pendingFileLockActive = NO;
            state->pendingFileLockId = 0;
            NSString *cacheRoot = state.cacheRoot;
            pthread_mutex_unlock(&state->stateLock);

            if ((response->common.msgFlags & CB_RESPONSE_OK) == 0 ||
                !response->requestedFormatData || response->common.dataLen < 4) {
                if (haveLock)
                    (void)send_client_unlock(state, lockId);
                return CHANNEL_RC_OK;
            }

            __weak MRClientClipboardState *weakState = state;
            MRClipboardFilePolicy policy = mr_clipboard_file_default_policy();
            MRClipboardRemoteFileBatch *batch = [MRClipboardRemoteFileBatch
                batchWithDescriptorBytes:response->requestedFormatData
                                  length:response->common.dataLen
                                  policy:policy
                               cacheRoot:cacheRoot
                          haveClipDataId:haveLock
                              clipDataId:lockId
                             sendRequest:^BOOL(uint32_t streamId,
                                               uint32_t listIndex,
                                               uint32_t dwFlags,
                                               uint64_t offset,
                                               uint32_t cbRequested,
                                               BOOL haveClip,
                                               uint32_t clipId) {
                                 MRClientClipboardState *strong = weakState;
                                 if (!strong)
                                     return NO;
                                 return send_client_file_contents_request(strong,
                                                                          streamId,
                                                                          listIndex,
                                                                          dwFlags,
                                                                          offset,
                                                                          cbRequested,
                                                                          haveClip,
                                                                          clipId);
                             }
                          unlockClipData:^(uint32_t clipId) {
                              MRClientClipboardState *strong = weakState;
                              if (strong)
                                  (void)send_client_unlock(strong, clipId);
                          }];
            if (!batch) {
                if (haveLock)
                    (void)send_client_unlock(state, lockId);
                return CHANNEL_RC_OK;
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                @autoreleasepool {
                    MRClipboardRemoteFileBatch *superseded = nil;
                    pthread_mutex_lock(&state->stateLock);
                    BOOL valid = (!state->destroyed && state->generation == offerGen);
                    if (valid) {
                        superseded = state.remoteFileBatch;
                        state.remoteFileBatch = batch;
                    }
                    pthread_mutex_unlock(&state->stateLock);
                    if (!valid) {
                        [batch cancel];
                        return;
                    }
                    if (superseded)
                        [superseded cancel];

                    NSPasteboard *pb = [NSPasteboard generalPasteboard];
                    NSInteger change = pb.changeCount;
                    if (change != offerChangeCount ||
                        ![batch writeLazyItemsToPasteboard:pb outChangeCount:&change]) {
                        pthread_mutex_lock(&state->stateLock);
                        if (state.remoteFileBatch == batch)
                            state.remoteFileBatch = nil;
                        pthread_mutex_unlock(&state->stateLock);
                        [batch cancel];
                        return;
                    }

                    pthread_mutex_lock(&state->stateLock);
                    if (!state->destroyed && state->generation == offerGen)
                        state->lastObservedChangeCount = change;
                    pthread_mutex_unlock(&state->stateLock);
                }
            });
            return CHANNEL_RC_OK;
        }

        /* Decode borrowed wire data on this callback thread, without making
         * the main pasteboard poll wait for a bitmap conversion. */
        NSString *text = state.receivedText;
        BOOL current = state->generation == offerGen;
        pthread_mutex_unlock(&state->stateLock);
        if (!current)
            return CHANNEL_RC_OK;
        NSData *png = nil;
        if ((response->common.msgFlags & CB_RESPONSE_OK) &&
            response->requestedFormatData && response->common.dataLen > 0) {
            if (format == CF_UNICODETEXT) {
                text = mr_clipboard_decode_unicode(response->requestedFormatData,
                                                   response->common.dataLen);
            } else if (format == CF_DIB) {
                png = mr_clipboard_png_from_dib(response->requestedFormatData,
                                                response->common.dataLen);
            } else {
                NSData *encoded = [NSData dataWithBytes:response->requestedFormatData
                                                 length:response->common.dataLen];
                if ([NSBitmapImageRep imageRepWithData:encoded])
                    png = encoded;
            }
        }

        pthread_mutex_lock(&state->stateLock);
        if (state->destroyed || state->generation != offerGen) {
            pthread_mutex_unlock(&state->stateLock);
            return CHANNEL_RC_OK;
        }
        BOOL moreImages = (state->remoteFormats.image != 0);
        if (moreImages) {
            state.receivedText = text;
            pthread_mutex_unlock(&state->stateLock);
            return request_next_remote_format(state);
        }

        state.receivedText = nil;
        pthread_mutex_unlock(&state->stateLock);

        if (!text && !png)
            return CHANNEL_RC_OK;

        dispatch_async(dispatch_get_main_queue(), ^{
            @autoreleasepool {
                pthread_mutex_lock(&state->stateLock);
                BOOL valid = (!state->destroyed && state->generation == offerGen);
                pthread_mutex_unlock(&state->stateLock);
                if (!valid)
                    return;

                NSPasteboard *pb = [NSPasteboard generalPasteboard];
                if (pb.changeCount != offerChangeCount)
                    return;
                [pb clearContents];
                if (text)
                    [pb setString:text forType:NSPasteboardTypeString];
                if (png)
                    [pb setData:png forType:NSPasteboardTypePNG];

                NSInteger change = pb.changeCount;
                pthread_mutex_lock(&state->stateLock);
                if (!state->destroyed && state->generation == offerGen)
                    state->lastObservedChangeCount = change;
                pthread_mutex_unlock(&state->stateLock);
            }
        });
        return CHANNEL_RC_OK;
    }
}

static UINT on_server_lock_clipboard_data(CliprdrClientContext *context,
                                          const CLIPRDR_LOCK_CLIPBOARD_DATA *lockData)
{
    @autoreleasepool {
        MRClientClipboard *clip = (MRClientClipboard *)context->custom;
        MRClientClipboardState *state = state_from_clip(clip);
        if (!state || !lockData)
            return CHANNEL_RC_OK;

        pthread_mutex_lock(&state->stateLock);
        if (!state->destroyed && state.localFileSnapshot) {
            NSNumber *key = @(lockData->clipDataId);
            if (!state.lockedLocalFiles[key]) {
                while (state.lockedLocalOrder.count >= MR_CLIENT_CLIPBOARD_MAX_LOCKED_FILE_SETS) {
                    NSNumber *oldest = state.lockedLocalOrder.firstObject;
                    [state.lockedLocalOrder removeObjectAtIndex:0];
                    [state.lockedLocalFiles removeObjectForKey:oldest];
                }
                [state.lockedLocalOrder addObject:key];
            }
            state.lockedLocalFiles[key] = state.localFileSnapshot;
        }
        pthread_mutex_unlock(&state->stateLock);
        return CHANNEL_RC_OK;
    }
}

static UINT on_server_unlock_clipboard_data(CliprdrClientContext *context,
                                            const CLIPRDR_UNLOCK_CLIPBOARD_DATA *unlockData)
{
    @autoreleasepool {
        MRClientClipboard *clip = (MRClientClipboard *)context->custom;
        MRClientClipboardState *state = state_from_clip(clip);
        if (!state || !unlockData)
            return CHANNEL_RC_OK;

        pthread_mutex_lock(&state->stateLock);
        NSNumber *key = @(unlockData->clipDataId);
        [state.lockedLocalFiles removeObjectForKey:key];
        [state.lockedLocalOrder removeObject:key];
        pthread_mutex_unlock(&state->stateLock);
        return CHANNEL_RC_OK;
    }
}

static UINT on_server_file_contents_request(CliprdrClientContext *context,
                                            const CLIPRDR_FILE_CONTENTS_REQUEST *request)
{
    @autoreleasepool {
        MRClientClipboard *clip = (MRClientClipboard *)context->custom;
        MRClientClipboardState *state = state_from_clip(clip);
        if (!state || !request)
            return CHANNEL_RC_OK;

        MRClipboardLocalFileSet *fileSet = nil;
        pthread_mutex_lock(&state->stateLock);
        if (!state->destroyed) {
            fileSet = request->haveClipDataId
                ? state.lockedLocalFiles[@(request->clipDataId)]
                : state.localFileSnapshot;
        }
        pthread_mutex_unlock(&state->stateLock);

        CLIPRDR_FILE_CONTENTS_RESPONSE resp = {0};
        resp.common.msgType = CB_FILECONTENTS_RESPONSE;
        resp.streamId = request->streamId;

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
            resp.common.msgFlags = CB_RESPONSE_OK;
            resp.cbRequested = (UINT32)payload.length;
            resp.requestedData = payload.length ? payload.bytes : NULL;
            resp.common.dataLen = 4 + resp.cbRequested;
        } else {
            resp.common.msgFlags = CB_RESPONSE_FAIL;
            resp.cbRequested = 0;
            resp.requestedData = NULL;
            resp.common.dataLen = 4;
        }

        pthread_mutex_lock(&state->channelLock);
        CliprdrClientContext *ctx = state->destroyed ? NULL : state->context;
        UINT rc = CHANNEL_RC_OK;
        if (ctx && ctx->ClientFileContentsResponse)
            rc = ctx->ClientFileContentsResponse(ctx, &resp);
        pthread_mutex_unlock(&state->channelLock);
        return rc;
    }
}

static UINT on_server_file_contents_response(CliprdrClientContext *context,
                                             const CLIPRDR_FILE_CONTENTS_RESPONSE *response)
{
    @autoreleasepool {
        MRClientClipboard *clip = (MRClientClipboard *)context->custom;
        MRClientClipboardState *state = state_from_clip(clip);
        if (!state || !response)
            return CHANNEL_RC_OK;

        MRClipboardRemoteFileBatch *batch = nil;
        pthread_mutex_lock(&state->stateLock);
        if (!state->destroyed)
            batch = state.remoteFileBatch;
        pthread_mutex_unlock(&state->stateLock);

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

MRClientClipboard *mr_client_clipboard_create(void)
{
    @autoreleasepool {
        MRClientClipboard *clip = (MRClientClipboard *)calloc(1, sizeof(*clip));
        if (!clip)
            return NULL;
        MRClientClipboardState *state = [MRClientClipboardState new];
        if (!state) {
            free(clip);
            return NULL;
        }
        clip->retainedState = (__bridge_retained void *)state;

        NSString *root = state.cacheRoot;
        MRClipboardFilePolicy policy = mr_clipboard_file_default_policy();
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                mr_clipboard_prune_cache(root, policy.cacheTTLSeconds, policy.cacheMaxBytes, nil);
            }
        });
        return clip;
    }
}

void mr_client_clipboard_destroy(MRClientClipboard *clip)
{
    if (!clip)
        return;
    @autoreleasepool {
        MRClientClipboardState *state = (__bridge_transfer MRClientClipboardState *)clip->retainedState;
        clip->retainedState = NULL;
        free(clip);
        if (!state)
            return;

        MRClipboardRemoteFileBatch *batchToCancel = nil;
        pthread_mutex_lock(&state->channelLock);
        pthread_mutex_lock(&state->stateLock);
        state->destroyed = YES;
        state->context = NULL;
        state->monitorReady = NO;
        batchToCancel = state.remoteFileBatch;
        state.remoteFileBatch = nil;
        [state.lockedLocalFiles removeAllObjects];
        [state.lockedLocalOrder removeAllObjects];
        pthread_mutex_unlock(&state->stateLock);
        pthread_mutex_unlock(&state->channelLock);

        if (batchToCancel)
            [batchToCancel cancel];
    }
}

bool mr_client_clipboard_attach(MRClientClipboard *clip, CliprdrClientContext *context)
{
    MRClientClipboardState *state = state_from_clip(clip);
    if (!state || !context)
        return false;

    pthread_mutex_lock(&state->channelLock);
    pthread_mutex_lock(&state->stateLock);
    state->context = context;
    state->monitorReady = NO;
    state->generation++;
    state->lastObservedChangeCount = -1;
    state.localTextSnapshot = nil;
    state.localPngSnapshot = nil;
    state.localFileSnapshot = nil;
    state->serverUseLongFormatNames = NO;
    state->serverStreamFileClipEnabled = NO;
    state->serverCanLockClipData = NO;
    state->pendingRequestFormat = 0;
    state->pendingRequestFileFormat = 0;
    state->pendingFileLockActive = NO;
    state->pendingFileLockId = 0;
    state->discardResponse = NO;
    memset(&state->remoteFormats, 0, sizeof(state->remoteFormats));
    state.receivedText = nil;
    pthread_mutex_unlock(&state->stateLock);
    pthread_mutex_unlock(&state->channelLock);

    context->custom = clip;
    context->ServerCapabilities = on_server_capabilities;
    context->MonitorReady = on_monitor_ready;
    context->ServerFormatList = on_server_format_list;
    context->ServerFormatListResponse = on_server_format_list_response;
    context->ServerFormatDataRequest = on_server_format_data_request;
    context->ServerFormatDataResponse = on_server_format_data_response;
    context->ServerLockClipboardData = on_server_lock_clipboard_data;
    context->ServerUnlockClipboardData = on_server_unlock_clipboard_data;
    context->ServerFileContentsRequest = on_server_file_contents_request;
    context->ServerFileContentsResponse = on_server_file_contents_response;
    return true;
}

void mr_client_clipboard_detach(MRClientClipboard *clip, CliprdrClientContext *context)
{
    MRClientClipboardState *state = state_from_clip(clip);
    if (!state)
        return;

    MRClipboardRemoteFileBatch *batchToCancel = nil;
    pthread_mutex_lock(&state->stateLock);
    if (state->context == context) {
        state->monitorReady = NO;
        state->generation++;
        batchToCancel = state.remoteFileBatch;
        state.remoteFileBatch = nil;
        state->pendingFileLockActive = NO;
        state->pendingFileLockId = 0;
        [state.lockedLocalFiles removeAllObjects];
        [state.lockedLocalOrder removeAllObjects];
    }
    pthread_mutex_unlock(&state->stateLock);

    if (batchToCancel)
        [batchToCancel cancel];

    pthread_mutex_lock(&state->channelLock);
    if (context && context->custom == clip)
        context->custom = NULL;
    pthread_mutex_lock(&state->stateLock);
    if (state->context == context)
        state->context = NULL;
    pthread_mutex_unlock(&state->stateLock);
    pthread_mutex_unlock(&state->channelLock);
}

void mr_client_clipboard_sync_local(MRClientClipboard *clip)
{
    MRClientClipboardState *state = state_from_clip(clip);
    if (!state)
        return;
    if ([NSThread isMainThread]) {
        sync_local_on_main(state, nil, NO);
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            sync_local_on_main(state, nil, NO);
        });
    }
}

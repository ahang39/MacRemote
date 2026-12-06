#import "rdp_client_clipboard.h"
#import "../input/clipboard_formats.h"

#import <AppKit/AppKit.h>
#import <pthread.h>
#import <stdlib.h>
#import <string.h>

#import <winpr/clipboard.h>
#import <winpr/wtypes.h>

struct MRClientClipboard {
    pthread_mutex_t lock;
    CliprdrClientContext *context;
    NSInteger lastObservedChangeCount;
    bool monitorReady;
    bool serverHasUnicode;
    bool serverHasDib;
    uint32_t pendingRequestFormat;
};

static UINT send_client_capabilities(CliprdrClientContext *context) {
    CLIPRDR_GENERAL_CAPABILITY_SET general = { 0 };
    general.capabilitySetType = CB_CAPSTYPE_GENERAL;
    general.capabilitySetLength = CB_CAPSTYPE_GENERAL_LEN;
    general.version = CB_CAPS_VERSION_2;
    general.generalFlags = CB_USE_LONG_FORMAT_NAMES;

    CLIPRDR_CAPABILITIES caps = { 0 };
    caps.cCapabilitiesSets = 1;
    caps.capabilitySets = (CLIPRDR_CAPABILITY_SET *)&general;
    return context->ClientCapabilities(context, &caps);
}

static void inspect_pasteboard_on_main(NSInteger *outChangeCount,
                                       bool *outHasText,
                                       bool *outHasImage) {
    __block NSInteger changeCount = -1;
    __block BOOL hasText = NO;
    __block BOOL hasImage = NO;

    void (^inspectBlock)(void) = ^{
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        changeCount = pb.changeCount;
        if (outHasText) {
            NSString *text = [pb stringForType:NSPasteboardTypeString];
            hasText = (text != nil && text.length > 0);
        }
        if (outHasImage) {
            hasImage = (mr_clipboard_png_from_pasteboard(pb) != nil);
        }
    };

    if ([NSThread isMainThread]) {
        inspectBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), inspectBlock);
    }

    if (outChangeCount) *outChangeCount = changeCount;
    if (outHasText) *outHasText = (hasText == YES);
    if (outHasImage) *outHasImage = (hasImage == YES);
}

static UINT send_format_list(CliprdrClientContext *context, bool hasText, bool hasImage) {
    if (!context || !context->ClientFormatList) {
        return CHANNEL_RC_OK;
    }

    CLIPRDR_FORMAT formats[2];
    memset(formats, 0, sizeof(formats));
    UINT32 count = 0;
    if (hasText) {
        formats[count++].formatId = CF_UNICODETEXT;
    }
    if (hasImage) {
        formats[count++].formatId = CF_DIB;
    }

    CLIPRDR_FORMAT_LIST list = { 0 };
    list.numFormats = count;
    list.formats = count > 0 ? formats : NULL;
    return context->ClientFormatList(context, &list);
}

static UINT on_server_capabilities(CliprdrClientContext *context,
                                   const CLIPRDR_CAPABILITIES *capabilities) {
    (void)context;
    (void)capabilities;
    return CHANNEL_RC_OK;
}

static UINT on_monitor_ready(CliprdrClientContext *context,
                             const CLIPRDR_MONITOR_READY *monitorReady) {
    (void)monitorReady;
    MRClientClipboard *clip = (MRClientClipboard *)context->custom;
    if (!clip) return CHANNEL_RC_OK;

    UINT rc = send_client_capabilities(context);
    if (rc != CHANNEL_RC_OK) return rc;

    /* Read pasteboard WITHOUT holding clip->lock to avoid AB-BA deadlock with main thread. */
    NSInteger changeCount = -1;
    bool hasText = false;
    bool hasImage = false;
    inspect_pasteboard_on_main(&changeCount, &hasText, &hasImage);

    pthread_mutex_lock(&clip->lock);
    bool attached = (clip->context == context);
    if (attached) {
        clip->monitorReady = true;
        clip->lastObservedChangeCount = changeCount;
    }
    pthread_mutex_unlock(&clip->lock);

    if (!attached) {
        return CHANNEL_RC_OK;
    }
    return send_format_list(context, hasText, hasImage);
}

static UINT on_server_format_list(CliprdrClientContext *context,
                                  const CLIPRDR_FORMAT_LIST *formatList) {
    MRClientClipboard *clip = (MRClientClipboard *)context->custom;
    if (!clip || !formatList) return CHANNEL_RC_OK;

    bool hasUnicode = false;
    bool hasDib = false;
    for (UINT32 i = 0; i < formatList->numFormats; i++) {
        uint32_t fmt = formatList->formats[i].formatId;
        if (fmt == CF_UNICODETEXT) {
            hasUnicode = true;
        } else if (fmt == CF_DIB) {
            hasDib = true;
        }
    }

    CLIPRDR_FORMAT_LIST_RESPONSE response = { 0 };
    response.common.msgFlags = CB_RESPONSE_OK;
    UINT rc = context->ClientFormatListResponse(context, &response);
    if (rc != CHANNEL_RC_OK) {
        return rc;
    }

    uint32_t targetFormat = 0;
    if (hasUnicode) {
        targetFormat = CF_UNICODETEXT;
    } else if (hasDib) {
        targetFormat = CF_DIB;
    }

    pthread_mutex_lock(&clip->lock);
    clip->serverHasUnicode = hasUnicode;
    clip->serverHasDib = hasDib;
    clip->pendingRequestFormat = targetFormat;
    pthread_mutex_unlock(&clip->lock);

    if (targetFormat != 0 && context->ClientFormatDataRequest) {
        CLIPRDR_FORMAT_DATA_REQUEST req = { 0 };
        req.requestedFormatId = targetFormat;
        return context->ClientFormatDataRequest(context, &req);
    }
    return CHANNEL_RC_OK;
}

static UINT on_server_format_list_response(CliprdrClientContext *context,
                                           const CLIPRDR_FORMAT_LIST_RESPONSE *response) {
    (void)context;
    (void)response;
    return CHANNEL_RC_OK;
}

static UINT on_server_format_data_request(CliprdrClientContext *context,
                                          const CLIPRDR_FORMAT_DATA_REQUEST *request) {
    if (!context || !request || !context->ClientFormatDataResponse) {
        return CHANNEL_RC_OK;
    }

    __block NSData *payload = nil;
    uint32_t requested = request->requestedFormatId;

    void (^readBlock)(void) = ^{
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (requested == CF_UNICODETEXT) {
            NSString *text = [pb stringForType:NSPasteboardTypeString];
            if (text) {
                payload = mr_clipboard_encode_unicode(mr_clipboard_windows_lines(text));
            }
        } else if (requested == CF_DIB) {
            NSData *png = mr_clipboard_png_from_pasteboard(pb);
            if (png) {
                payload = mr_clipboard_dib_from_png(png);
            }
        }
    };

    if ([NSThread isMainThread]) {
        readBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), readBlock);
    }

    CLIPRDR_FORMAT_DATA_RESPONSE resp = { 0 };
    if (payload && payload.length > 0) {
        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.common.dataLen = (UINT32)payload.length;
        resp.requestedFormatData = (const BYTE *)payload.bytes;
    } else {
        resp.common.msgFlags = CB_RESPONSE_FAIL;
        resp.common.dataLen = 0;
        resp.requestedFormatData = NULL;
    }
    return context->ClientFormatDataResponse(context, &resp);
}

static UINT on_server_format_data_response(CliprdrClientContext *context,
                                           const CLIPRDR_FORMAT_DATA_RESPONSE *response) {
    MRClientClipboard *clip = (MRClientClipboard *)context->custom;
    if (!clip || !response) return CHANNEL_RC_OK;
    if ((response->common.msgFlags & CB_RESPONSE_OK) == 0 ||
        !response->requestedFormatData || response->common.dataLen == 0) {
        return CHANNEL_RC_OK;
    }

    pthread_mutex_lock(&clip->lock);
    uint32_t format = clip->pendingRequestFormat;
    clip->pendingRequestFormat = 0;
    pthread_mutex_unlock(&clip->lock);

    NSData *copy = [NSData dataWithBytes:response->requestedFormatData
                                  length:response->common.dataLen];

    void (^writeBlock)(void) = ^{
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (format == CF_UNICODETEXT) {
            NSString *decoded = mr_clipboard_decode_unicode(
                (const uint8_t *)copy.bytes, copy.length);
            if (decoded) {
                NSString *macText = mr_clipboard_mac_lines(decoded);
                [pb clearContents];
                [pb setString:macText forType:NSPasteboardTypeString];
                pthread_mutex_lock(&clip->lock);
                clip->lastObservedChangeCount = pb.changeCount;
                pthread_mutex_unlock(&clip->lock);
            }
        } else if (format == CF_DIB) {
            NSData *png = mr_clipboard_png_from_dib(
                (const uint8_t *)copy.bytes, copy.length);
            if (png) {
                [pb clearContents];
                [pb setData:png forType:NSPasteboardTypePNG];
                pthread_mutex_lock(&clip->lock);
                clip->lastObservedChangeCount = pb.changeCount;
                pthread_mutex_unlock(&clip->lock);
            }
        }
    };

    if ([NSThread isMainThread]) {
        writeBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), writeBlock);
    }
    return CHANNEL_RC_OK;
}

MRClientClipboard *mr_client_clipboard_create(void) {
    MRClientClipboard *clip = (MRClientClipboard *)calloc(1, sizeof(*clip));
    if (!clip) return NULL;
    if (pthread_mutex_init(&clip->lock, NULL) != 0) {
        free(clip);
        return NULL;
    }
    clip->lastObservedChangeCount = -1;
    return clip;
}

void mr_client_clipboard_destroy(MRClientClipboard *clip) {
    if (!clip) return;
    pthread_mutex_lock(&clip->lock);
    clip->context = NULL;
    clip->monitorReady = false;
    pthread_mutex_unlock(&clip->lock);
    pthread_mutex_destroy(&clip->lock);
    free(clip);
}

bool mr_client_clipboard_attach(MRClientClipboard *clip, CliprdrClientContext *context) {
    if (!clip || !context) return false;
    pthread_mutex_lock(&clip->lock);
    clip->context = context;
    clip->monitorReady = false;
    context->custom = clip;
    context->ServerCapabilities = on_server_capabilities;
    context->MonitorReady = on_monitor_ready;
    context->ServerFormatList = on_server_format_list;
    context->ServerFormatListResponse = on_server_format_list_response;
    context->ServerFormatDataRequest = on_server_format_data_request;
    context->ServerFormatDataResponse = on_server_format_data_response;
    pthread_mutex_unlock(&clip->lock);
    return true;
}

void mr_client_clipboard_detach(MRClientClipboard *clip, CliprdrClientContext *context) {
    if (!clip) return;
    pthread_mutex_lock(&clip->lock);
    if (context && context->custom == clip) {
        context->custom = NULL;
    }
    if (clip->context == context) {
        clip->context = NULL;
        clip->monitorReady = false;
    }
    pthread_mutex_unlock(&clip->lock);
}

void mr_client_clipboard_sync_local(MRClientClipboard *clip) {
    if (!clip) return;

    pthread_mutex_lock(&clip->lock);
    bool ready = (clip->context != NULL && clip->monitorReady);
    NSInteger lastObserved = clip->lastObservedChangeCount;
    pthread_mutex_unlock(&clip->lock);
    if (!ready) {
        return;
    }

    NSInteger currentCount = lastObserved;
    inspect_pasteboard_on_main(&currentCount, NULL, NULL);
    if (currentCount == lastObserved) {
        return;
    }

    bool hasText = false;
    bool hasImage = false;
    inspect_pasteboard_on_main(&currentCount, &hasText, &hasImage);

    pthread_mutex_lock(&clip->lock);
    CliprdrClientContext *ctx = clip->monitorReady ? clip->context : NULL;
    if (ctx) {
        clip->lastObservedChangeCount = currentCount;
        (void)send_format_list(ctx, hasText, hasImage);
    }
    pthread_mutex_unlock(&clip->lock);
}

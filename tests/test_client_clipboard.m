/* Exercise the client bridge against a private pasteboard and a mock channel. */
#import "../src/client/rdp_client_clipboard.m"
#include <stdio.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "clipboard check failed at %d\n", __LINE__); exit(1); } } while (0)

static unsigned offers;
static uint32_t lastFormat;

static UINT capture_offer(CliprdrClientContext *context, const CLIPRDR_FORMAT_LIST *list)
{
    (void)context;
    CHECK(list && list->numFormats > 0);
    offers++;
    lastFormat = list->formats[0].formatId;
    return CHANNEL_RC_OK;
}

static void wait_for_snapshot(MRClientClipboardState *state)
{
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3];
    while (state->preparingLocal && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    CHECK(!state->preparingLocal);
}

int main(void)
{
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard pasteboardWithUniqueName];
        MRClientClipboardState *state = [MRClientClipboardState new];
        CliprdrClientContext context = {0};
        context.ClientFormatList = capture_offer;
        state->context = &context;
        state->monitorReady = YES;
        state->serverUseLongFormatNames = YES;
        state->serverStreamFileClipEnabled = YES;

        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
            initWithBitmapDataPlanes:NULL pixelsWide:2 pixelsHigh:3 bitsPerSample:8
            samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
            bytesPerRow:0 bitsPerPixel:0];
        CHECK(rep != nil);
        memset(rep.bitmapData, 255, (size_t)rep.bytesPerRow * 3);
        NSData *tiff = rep.TIFFRepresentation;
        [pb clearContents];
        CHECK([pb setData:tiff forType:NSPasteboardTypeTIFF]);
        sync_local_on_main(state, pb, NO);
        CHECK(state->preparingLocal && offers == 0);
        wait_for_snapshot(state);
        NSBitmapImageRep *decoded = [NSBitmapImageRep imageRepWithData:state.localPngSnapshot];
        CHECK(decoded.pixelsWide == 2 && decoded.pixelsHigh == 3);
        CHECK(offers == 1 && lastFormat == CF_DIB);

        /* Completion is queued on main, so superseding before yielding is deterministic. */
        [pb clearContents];
        CHECK([pb setData:tiff forType:NSPasteboardTypeTIFF]);
        sync_local_on_main(state, pb, NO);
        CHECK(state->preparingLocal);
        [pb clearContents];
        CHECK([pb setString:@"newer" forType:NSPasteboardTypeString]);
        sync_local_on_main(state, pb, NO);
        CHECK(offers == 2 && lastFormat == CF_UNICODETEXT);
        wait_for_snapshot(state);
        CHECK(offers == 2 && [state.localTextSnapshot isEqualToString:@"newer"]);
        CHECK(!state.localPngSnapshot);

        [pb clearContents];
        CHECK([pb setData:tiff forType:NSPasteboardTypeTIFF]);
        sync_local_on_main(state, pb, NO);
        state->generation++;
        wait_for_snapshot(state);
        CHECK(offers == 2 && !state.localPngSnapshot);

        /* A second image copied before the first conversion returns must
         * be offered without a timer tick. */
        [pb clearContents];
        CHECK([pb setData:tiff forType:NSPasteboardTypeTIFF]);
        sync_local_on_main(state, pb, NO);
        CHECK(state->preparingLocal);
        [pb clearContents];
        CHECK([pb setData:tiff forType:NSPasteboardTypeTIFF]);
        sync_local_on_main(state, pb, NO);
        wait_for_snapshot(state);
        CHECK(offers == 3 && lastFormat == CF_DIB && state->lastObservedChangeCount == pb.changeCount);

        /* Reattach resets the observed count even when the pasteboard did not change. */
        [pb clearContents];
        CHECK([pb setData:tiff forType:NSPasteboardTypeTIFF]);
        sync_local_on_main(state, pb, NO);
        CHECK(state->preparingLocal);
        state->generation++;
        state->lastObservedChangeCount = -1;
        sync_local_on_main(state, pb, YES);
        wait_for_snapshot(state);
        CHECK(offers == 4 && lastFormat == CF_DIB && state->lastObservedChangeCount == pb.changeCount);

        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSURL *folder = [NSURL fileURLWithPath:path isDirectory:YES];
        NSFileManager *fm = NSFileManager.defaultManager;
        CHECK([fm createDirectoryAtURL:folder withIntermediateDirectories:NO attributes:nil error:NULL]);
        CHECK([NSData.data writeToURL:[folder URLByAppendingPathComponent:@"sample.txt"] atomically:YES]);
        [pb clearContents];
        CHECK([pb writeObjects:@[folder]]);
        sync_local_on_main(state, pb, NO);
        CHECK(state->preparingLocal);
        sync_local_on_main(state, pb, NO);
        wait_for_snapshot(state);
        CHECK(offers == 5 && lastFormat == MR_CLIENT_CLIPBOARD_FILEGROUP_FORMAT);
        CHECK(state.localFileSnapshot.count == 2 && !state.localTextSnapshot);
        CHECK([fm removeItemAtURL:folder error:NULL]);
        [pb releaseGlobally];
    }
    return 0;
}

#ifndef MACREMOTE_RDP_CLIENT_CLIPBOARD_H
#define MACREMOTE_RDP_CLIENT_CLIPBOARD_H

#include <stdbool.h>
#include <freerdp/client/cliprdr.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MRClientClipboard MRClientClipboard;

MRClientClipboard *mr_client_clipboard_create(void);
void mr_client_clipboard_destroy(MRClientClipboard *clip);

bool mr_client_clipboard_attach(MRClientClipboard *clip, CliprdrClientContext *context);
void mr_client_clipboard_detach(MRClientClipboard *clip, CliprdrClientContext *context);

/* Poll local macOS NSPasteboard and announce changes to the remote host if changed. */
void mr_client_clipboard_sync_local(MRClientClipboard *clip);

#ifdef __cplusplus
}
#endif

#endif /* MACREMOTE_RDP_CLIENT_CLIPBOARD_H */

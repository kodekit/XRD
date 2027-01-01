#include "xrd_net.h"
#include "xrd_rdp.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <freerdp/addin.h>
#include <freerdp/channels/channels.h>
#include <freerdp/channels/cliprdr.h>
#include <freerdp/channels/disp.h>
#include <freerdp/channels/rdpgfx.h>
#include <freerdp/client.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/disp.h>
#include <freerdp/codec/color.h>
#include <freerdp/error.h>
#include <freerdp/event.h>
#include <freerdp/freerdp.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/gdi/gfx.h>
#include <freerdp/graphics.h>
#include <freerdp/log.h>
#include <freerdp/settings.h>
#include <freerdp/transport_io.h>
#include <freerdp/version.h>
#include <winpr/clipboard.h>
#include <winpr/sysinfo.h>
#include <winpr/string.h>
#include <winpr/synch.h>
#include <winpr/user.h>

#include <openssl/bio.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/x509.h>

#define CLIPBOARD_LIMIT (8u * 1024 * 1024)
#define TEXT_FORMAT CF_UNICODETEXT

typedef enum { CMD_SCANCODE, CMD_UNICODE, CMD_MOUSE, CMD_MOUSE_EX, CMD_LOCKS, CMD_RESIZE, CMD_CLIPBOARD, CMD_SUPPRESS } cmd_type;

typedef struct cmd {
  struct cmd *next;
  cmd_type type;
  uint32_t a, b, c;
  char *text;
  size_t len;
} cmd;

typedef struct {
  rdpClientContext common;  // must be first
  xrd_rdp *owner;
} xrd_context;

typedef struct {
  rdpPointer base;  // must be first
  BYTE *pixels;
} xrd_pointer;

struct xrd_rdp {
  xrd_rdp_callbacks cb;
  rdpContext *context;
  pthread_t thread;
  atomic_bool stopping;
  HANDLE wake;

  pthread_mutex_t queue_lock;
  cmd *head, *tail;

  pthread_mutex_t stats_lock;
  xrd_rdp_stats stats;

  // Session thread only
  int fd;
  bool certificate_rejected, answered, connected, suppressed;
  CliprdrClientContext *clipboard;
  bool clipboard_ready;
  DispClientContext *display;
  bool display_ready;
  uint32_t want_w, want_h, want_scale;

  // Shared with the thread of the clipboard channel
  pthread_mutex_t clip_lock;
  char *local_text;
  size_t local_len;
  atomic_bool requested;             // we asked for the remote text
  atomic_int offer_tries, ask_tries; // attempts left while Windows reports a busy clipboard
  atomic_bool offer_again, ask_again;
};

static xrd_rdp *owner_of(rdpContext *context) { return ((xrd_context *)context)->owner; }

// ---- Queue ---------------------------------------------------------------------------------

static void push(xrd_rdp *r, cmd_type type, uint32_t a, uint32_t b, uint32_t c, char *text, size_t len) {
  cmd *m = calloc(1, sizeof *m);
  if (!m) { free(text); return; }
  *m = (cmd){.type = type, .a = a, .b = b, .c = c, .text = text, .len = len};
  pthread_mutex_lock(&r->queue_lock);
  if (type == CMD_MOUSE && a == PTR_FLAGS_MOVE && r->tail && r->tail->type == CMD_MOUSE && r->tail->a == PTR_FLAGS_MOVE) {
    // Only the newest position matters when several moves are still waiting.
    r->tail->b = b;
    r->tail->c = c;
    free(m);
  } else {
    if (r->tail) r->tail->next = m; else r->head = m;
    r->tail = m;
  }
  pthread_mutex_unlock(&r->queue_lock);
  SetEvent(r->wake);
}

static cmd *take_all(xrd_rdp *r) {
  pthread_mutex_lock(&r->queue_lock);
  cmd *list = r->head;
  r->head = r->tail = NULL;
  pthread_mutex_unlock(&r->queue_lock);
  return list;
}

static void free_list(cmd *m) {
  while (m) {
    cmd *next = m->next;
    free(m->text);
    free(m);
    m = next;
  }
}

// ---- Clipboard -----------------------------------------------------------------------------

#define CLIPBOARD_TRIES 8
#define CLIPBOARD_RETRY_MS 250

static UINT send_format_list(xrd_rdp *r) {
  CLIPRDR_FORMAT format = {.formatId = TEXT_FORMAT, .formatName = NULL};
  CLIPRDR_FORMAT_LIST list = {0};
  list.common.msgType = CB_FORMAT_LIST;
  pthread_mutex_lock(&r->clip_lock);
  list.numFormats = r->local_text ? 1 : 0;
  pthread_mutex_unlock(&r->clip_lock);
  list.formats = &format;
  return r->clipboard->ClientFormatList(r->clipboard, &list);
}

static UINT request_text(xrd_rdp *r) {
  CLIPRDR_FORMAT_DATA_REQUEST req = {0};
  req.common.msgType = CB_FORMAT_DATA_REQUEST;
  req.requestedFormatId = TEXT_FORMAT;
  atomic_store(&r->requested, true);
  return r->clipboard->ClientFormatDataRequest(r->clipboard, &req);
}

// Windows refuses while any program has its clipboard open, so ask again a moment later.
static bool retry_clipboard(xrd_rdp *r) {
  bool offer = atomic_exchange(&r->offer_again, false), ask = atomic_exchange(&r->ask_again, false);
  if (!r->clipboard || !r->clipboard_ready) return true;
  if (offer && send_format_list(r) != CHANNEL_RC_OK) return false;
  return !ask || request_text(r) == CHANNEL_RC_OK;
}

static UINT on_monitor_ready(CliprdrClientContext *c, const CLIPRDR_MONITOR_READY *ready) {
  (void)ready;
  xrd_rdp *r = c->custom;
  CLIPRDR_GENERAL_CAPABILITY_SET general = {0};
  general.capabilitySetType = CB_CAPSTYPE_GENERAL;
  general.capabilitySetLength = 12;
  general.version = CB_CAPS_VERSION_2;
  general.generalFlags = CB_USE_LONG_FORMAT_NAMES;
  CLIPRDR_CAPABILITIES caps = {0};
  caps.cCapabilitiesSets = 1;
  caps.capabilitySets = (CLIPRDR_CAPABILITY_SET *)&general;
  UINT rc = c->ClientCapabilities(c, &caps);
  if (rc != CHANNEL_RC_OK) return rc;
  r->clipboard_ready = true;
  rc = send_format_list(r);
  if (r->cb.clipboard_ready) r->cb.clipboard_ready(r->cb.user);
  return rc;
}

static UINT on_server_caps(CliprdrClientContext *c, const CLIPRDR_CAPABILITIES *caps) {
  (void)c; (void)caps;
  return CHANNEL_RC_OK;
}

static UINT on_server_formats(CliprdrClientContext *c, const CLIPRDR_FORMAT_LIST *list) {
  xrd_rdp *r = c->custom;
  CLIPRDR_FORMAT_LIST_RESPONSE ok = {0};
  ok.common.msgType = CB_FORMAT_LIST_RESPONSE;
  ok.common.msgFlags = CB_RESPONSE_OK;
  UINT rc = c->ClientFormatListResponse(c, &ok);
  if (rc != CHANNEL_RC_OK) return rc;
  atomic_store(&r->ask_again, false);
  for (UINT32 i = 0; i < list->numFormats; i++) {
    if (list->formats[i].formatId != TEXT_FORMAT) continue;
    atomic_store(&r->offer_again, false);  // the remote text is newer than ours
    atomic_store(&r->ask_tries, CLIPBOARD_TRIES);
    return request_text(r);
  }
  return CHANNEL_RC_OK;
}

static UINT on_formats_response(CliprdrClientContext *c, const CLIPRDR_FORMAT_LIST_RESPONSE *resp) {
  xrd_rdp *r = c->custom;
  if (!(resp->common.msgFlags & CB_RESPONSE_OK) && atomic_fetch_sub(&r->offer_tries, 1) > 0) {
    atomic_store(&r->offer_again, true);
    SetEvent(r->wake);
  }
  return CHANNEL_RC_OK;
}

// The remote side pastes: answer with our text as UTF-16 with CRLF line ends.
static UINT on_data_request(CliprdrClientContext *c, const CLIPRDR_FORMAT_DATA_REQUEST *req) {
  xrd_rdp *r = c->custom;
  CLIPRDR_FORMAT_DATA_RESPONSE resp = {0};
  resp.common.msgType = CB_FORMAT_DATA_RESPONSE;
  resp.common.msgFlags = CB_RESPONSE_FAIL;
  WCHAR *wide = NULL;
  pthread_mutex_lock(&r->clip_lock);
  if (req->requestedFormatId == TEXT_FORMAT && r->local_text) {
    size_t extra = 0;
    for (size_t i = 0; i < r->local_len; i++) if (r->local_text[i] == '\n') extra++;
    char *crlf = malloc(r->local_len + extra + 1);
    if (crlf) {
      size_t n = 0;
      for (size_t i = 0; i < r->local_len; i++) {
        if (r->local_text[i] == '\n' && (i == 0 || r->local_text[i - 1] != '\r')) crlf[n++] = '\r';
        crlf[n++] = r->local_text[i];
      }
      size_t chars = 0;
      wide = ConvertUtf8NToWCharAlloc(crlf, n, &chars);
      free(crlf);
      if (wide) {
        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.common.dataLen = (UINT32)((chars + 1) * sizeof(WCHAR));
        resp.requestedFormatData = (const BYTE *)wide;
      }
    }
  }
  pthread_mutex_unlock(&r->clip_lock);
  UINT rc = c->ClientFormatDataResponse(c, &resp);
  free(wide);
  return rc;
}

static UINT on_data_response(CliprdrClientContext *c, const CLIPRDR_FORMAT_DATA_RESPONSE *resp) {
  xrd_rdp *r = c->custom;
  if (!atomic_exchange(&r->requested, false)) return CHANNEL_RC_OK;
  if (!(resp->common.msgFlags & CB_RESPONSE_OK)) {
    if (atomic_fetch_sub(&r->ask_tries, 1) > 0) { atomic_store(&r->ask_again, true); SetEvent(r->wake); }
    return CHANNEL_RC_OK;
  }
  if (!resp->requestedFormatData) return CHANNEL_RC_OK;
  if (resp->common.dataLen > CLIPBOARD_LIMIT) return CHANNEL_RC_OK;
  size_t chars = resp->common.dataLen / sizeof(WCHAR);
  WCHAR *wide = calloc(chars + 1, sizeof(WCHAR));  // aligned copy, always terminated
  if (!wide) return CHANNEL_RC_OK;
  memcpy(wide, resp->requestedFormatData, chars * sizeof(WCHAR));
  size_t used = 0;
  while (used < chars && wide[used]) used++;
  size_t len = 0;
  char *text = used ? ConvertWCharNToUtf8Alloc(wide, used, &len) : NULL;
  free(wide);
  if (text) {
    size_t n = 0;
    for (size_t i = 0; i < len; i++) if (!(text[i] == '\r' && i + 1 < len && text[i + 1] == '\n')) text[n++] = text[i];
    if (r->cb.clipboard_text) r->cb.clipboard_text(r->cb.user, text, n);
    free(text);
  }
  return CHANNEL_RC_OK;
}

// ---- Display control -----------------------------------------------------------------------

static void send_layout(xrd_rdp *r) {
  if (!r->display_ready || !r->want_w || !r->want_h) return;
  DISPLAY_CONTROL_MONITOR_LAYOUT m = {0};
  m.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
  m.Width = r->want_w & ~1u;  // the protocol needs an even width
  m.Height = r->want_h;
  if (m.Width < DISPLAY_CONTROL_MIN_MONITOR_WIDTH) m.Width = DISPLAY_CONTROL_MIN_MONITOR_WIDTH;
  if (m.Height < DISPLAY_CONTROL_MIN_MONITOR_HEIGHT) m.Height = DISPLAY_CONTROL_MIN_MONITOR_HEIGHT;
  if (m.Width > DISPLAY_CONTROL_MAX_MONITOR_WIDTH) m.Width = DISPLAY_CONTROL_MAX_MONITOR_WIDTH;
  if (m.Height > DISPLAY_CONTROL_MAX_MONITOR_HEIGHT) m.Height = DISPLAY_CONTROL_MAX_MONITOR_HEIGHT;
  m.Orientation = ORIENTATION_LANDSCAPE;
  m.DesktopScaleFactor = r->want_scale;
  m.DeviceScaleFactor = 100;
  (void)r->display->SendMonitorLayout(r->display, 1, &m);
  r->want_w = r->want_h = 0;
}

static UINT on_display_caps(DispClientContext *d, UINT32 monitors, UINT32 a, UINT32 b) {
  (void)monitors; (void)a; (void)b;
  xrd_rdp *r = d->custom;
  r->display_ready = true;
  if (r->cb.display_control) r->cb.display_control(r->cb.user);
  send_layout(r);
  return CHANNEL_RC_OK;
}

static void on_channel_connected(void *ctx, const ChannelConnectedEventArgs *e) {
  xrd_rdp *r = owner_of(ctx);
  if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
    CliprdrClientContext *c = e->pInterface;
    r->clipboard = c;
    c->custom = r;
    c->MonitorReady = on_monitor_ready;
    c->ServerCapabilities = on_server_caps;
    c->ServerFormatList = on_server_formats;
    c->ServerFormatListResponse = on_formats_response;
    c->ServerFormatDataRequest = on_data_request;
    c->ServerFormatDataResponse = on_data_response;
  } else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
    r->display = e->pInterface;
    r->display->custom = r;
    r->display->DisplayControlCaps = on_display_caps;
  } else {
    freerdp_client_OnChannelConnectedEventHandler(ctx, e);
  }
}

static void on_channel_disconnected(void *ctx, const ChannelDisconnectedEventArgs *e) {
  xrd_rdp *r = owner_of(ctx);
  if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
    r->clipboard = NULL;
    r->clipboard_ready = false;
  } else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
    r->display = NULL;
    r->display_ready = false;
  } else {
    freerdp_client_OnChannelDisconnectedEventHandler(ctx, e);
  }
}

// ---- Drawing -------------------------------------------------------------------------------

static BOOL on_begin_paint(rdpContext *context) {
  HGDI_DC hdc = context->gdi->primary->hdc;
  hdc->hwnd->invalid->null = TRUE;
  hdc->hwnd->ninvalid = 0;
  return TRUE;
}

static BOOL on_end_paint(rdpContext *context) {
  xrd_rdp *r = owner_of(context);
  rdpGdi *gdi = context->gdi;
  HGDI_WND win = gdi->primary->hdc->hwnd;
  if (win->invalid->null || gdi->suppressOutput) return TRUE;
  int64_t x = win->invalid->x, y = win->invalid->y, w = win->invalid->w, h = win->invalid->h;
  if (x < 0) { w += x; x = 0; }
  if (y < 0) { h += y; y = 0; }
  if (x + w > gdi->width) w = gdi->width - x;
  if (y + h > gdi->height) h = gdi->height - y;
  if (w > 0 && h > 0)
    r->cb.frame(r->cb.user, gdi->primary_buffer, gdi->stride, (uint32_t)x, (uint32_t)y, (uint32_t)w, (uint32_t)h);
  return TRUE;
}

static BOOL on_desktop_resize(rdpContext *context) {
  xrd_rdp *r = owner_of(context);
  uint32_t w = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth);
  uint32_t h = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight);
  if (!gdi_resize(context->gdi, w, h)) return FALSE;
  r->cb.resize(r->cb.user, w, h);
  return TRUE;
}

static BOOL pointer_new(rdpContext *context, rdpPointer *base) {
  xrd_pointer *p = (xrd_pointer *)base;
  size_t size = 4ull * base->width * base->height;
  if (!size || base->width > 384 || base->height > 384) return FALSE;
  p->pixels = calloc(1, size);
  if (!p->pixels) return FALSE;
  if (!freerdp_image_copy_from_pointer_data(p->pixels, PIXEL_FORMAT_BGRA32, 0, 0, 0, base->width, base->height,
                                            base->xorMaskData, base->lengthXorMask, base->andMaskData,
                                            base->lengthAndMask, base->xorBpp, &context->gdi->palette)) {
    free(p->pixels);
    p->pixels = NULL;
    return FALSE;
  }
  for (size_t i = 0; i < size; i += 4) {  // premultiply
    unsigned a = p->pixels[i + 3];
    for (int k = 0; k < 3; k++) p->pixels[i + k] = (BYTE)(p->pixels[i + k] * a / 255);
  }
  return TRUE;
}

static void pointer_free(rdpContext *context, rdpPointer *base) {
  (void)context;
  free(((xrd_pointer *)base)->pixels);
  ((xrd_pointer *)base)->pixels = NULL;
}

static BOOL pointer_set(rdpContext *context, rdpPointer *base) {
  xrd_rdp *r = owner_of(context);
  r->cb.cursor(r->cb.user, ((xrd_pointer *)base)->pixels, base->width, base->height, base->xPos, base->yPos, false);
  return TRUE;
}

static BOOL pointer_set_null(rdpContext *context) {
  xrd_rdp *r = owner_of(context);
  r->cb.cursor(r->cb.user, NULL, 0, 0, 0, 0, true);
  return TRUE;
}

static BOOL pointer_set_default(rdpContext *context) {
  xrd_rdp *r = owner_of(context);
  r->cb.cursor(r->cb.user, NULL, 0, 0, 0, 0, false);
  return TRUE;
}

static BOOL pointer_set_position(rdpContext *context, UINT32 x, UINT32 y) {
  (void)context; (void)x; (void)y;  // the Mac pointer always stays under the user's control
  return TRUE;
}

// ---- Connection ----------------------------------------------------------------------------

static int on_certificate(freerdp *instance, const BYTE *pem, size_t len, const char *host, UINT16 port, DWORD flags) {
  (void)host; (void)port; (void)flags;
  xrd_rdp *r = owner_of(instance->context);
  int result = -1;
  BIO *bio = BIO_new_mem_buf(pem, (int)len);
  X509 *cert = bio ? PEM_read_bio_X509(bio, NULL, NULL, NULL) : NULL;
  if (cert) {
    unsigned char md[EVP_MAX_MD_SIZE];
    unsigned n = 0;
    char hex[96] = "", subject[256] = "";
    if (X509_digest(cert, EVP_sha256(), md, &n) && n == 32) {
      for (unsigned i = 0; i < n; i++) snprintf(hex + i * 3, 4, i + 1 < n ? "%02x:" : "%02x", md[i]);
      X509_NAME_oneline(X509_get_subject_name(cert), subject, sizeof subject);
      if (r->cb.certificate(r->cb.user, hex, subject)) result = 1;
    }
  }
  X509_free(cert);
  BIO_free(bio);
  if (result != 1) r->certificate_rejected = true;
  return result;
}

static BOOL on_authenticate(freerdp *instance, char **user, char **password, char **domain, rdp_auth_reason reason) {
  (void)instance; (void)domain;
  // XRD asks before it connects, so there is nothing left to ask here.
  if (reason == AUTH_RDP || reason == AUTH_TLS) return TRUE;  // the server shows its own login screen
  return *user && **user && *password && **password;
}

static pTCPConnect default_tcp_connect;  // the same library function for every session

static int on_tcp_connect(rdpContext *context, rdpSettings *settings, const char *host, int port, DWORD timeout) {
  xrd_rdp *r = owner_of(context);
  r->fd = default_tcp_connect(context, settings, host, port, timeout);
  if (r->fd >= 0) r->answered = true;
  return r->fd;
}

static BOOL on_pre_connect(freerdp *instance) {
  rdpContext *context = instance->context;
  if (PubSub_SubscribeChannelConnected(context->pubSub, on_channel_connected) < 0) return FALSE;
  if (PubSub_SubscribeChannelDisconnected(context->pubSub, on_channel_disconnected) < 0) return FALSE;
  const rdpTransportIo *io = freerdp_get_io_callbacks(context);
  if (io) {
    rdpTransportIo mine = *io;
    if (mine.TCPConnect != on_tcp_connect) default_tcp_connect = mine.TCPConnect;
    mine.TCPConnect = on_tcp_connect;
    if (!freerdp_set_io_callbacks(context, &mine)) return FALSE;
  }
  return TRUE;
}

static BOOL on_post_connect(freerdp *instance) {
  rdpContext *context = instance->context;
  xrd_rdp *r = owner_of(context);
  if (!gdi_init(instance, PIXEL_FORMAT_BGRX32)) return FALSE;
  rdpPointer pointer = {0};
  pointer.size = sizeof(xrd_pointer);
  pointer.New = pointer_new;
  pointer.Free = pointer_free;
  pointer.Set = pointer_set;
  pointer.SetNull = pointer_set_null;
  pointer.SetDefault = pointer_set_default;
  pointer.SetPosition = pointer_set_position;
  graphics_register_pointer(context->graphics, &pointer);
  context->update->BeginPaint = on_begin_paint;
  context->update->EndPaint = on_end_paint;
  context->update->DesktopResize = on_desktop_resize;
  r->connected = true;
  r->cb.resize(r->cb.user, (uint32_t)context->gdi->width, (uint32_t)context->gdi->height);
  r->cb.state(r->cb.user, XRD_RDP_CONNECTED, XRD_ERR_NONE, "");
  return TRUE;
}

static void on_post_disconnect(freerdp *instance) {
  PubSub_UnsubscribeChannelConnected(instance->context->pubSub, on_channel_connected);
  PubSub_UnsubscribeChannelDisconnected(instance->context->pubSub, on_channel_disconnected);
  gdi_free(instance);
}

static void update_stats(xrd_rdp *r) {
  xrd_rdp_stats s = {.rtt_ms = -1};
  size_t n = freerdp_client_stats_max_index();
  for (size_t i = 0; i < n; i++) {
    const char *name = freerdp_client_stats_name_for_index(i);
    uint64_t v = freerdp_client_stats_value_for_index(r->context, i);
    if (!v) continue;
    if (!strcmp(name, "NETWORK_BYTES_RECEIVED")) s.bytes_in = v;
    else if (!strcmp(name, "NETWORK_BYTES_SENT")) s.bytes_out = v;
    else if (!strcmp(name, "NETWORK_RTT_AVERAGE_MS")) s.rtt_ms = (double)v;
    else if (!strcmp(name, "NETWORK_BANDWIDTH_KBPS")) s.bandwidth_kbps = (uint32_t)v;
    else if (!strcmp(name, "GFX_CAPS_VERSION")) s.gfx_version = (uint32_t)v;
    else if (!strcmp(name, "RDPGFX_CODECID_AVC420") || !strcmp(name, "RDPGFX_CODECID_AVC444") ||
             !strcmp(name, "RDPGFX_CODECID_AVC444v2")) s.avc_frames += v;
    else if (!strcmp(name, "RDPGFX_CODECID_CAPROGRESSIVE") || !strcmp(name, "RDPGFX_CODECID_CAPROGRESSIVE_V2")) s.progressive_frames += v;
    else if (!strcmp(name, "RDPGFX_CODECID_CAVIDEO")) s.remotefx_frames += v;
  }
  if (s.rtt_ms < 0) s.rtt_ms = xrd_socket_rtt_ms(r->fd);
  pthread_mutex_lock(&r->stats_lock);
  r->stats = s;
  pthread_mutex_unlock(&r->stats_lock);
}

static bool run_commands(xrd_rdp *r) {
  rdpInput *input = r->context->input;
  cmd *list = take_all(r);
  bool ok = true;
  for (cmd *m = list; m && ok; m = m->next) {
    switch (m->type) {
      case CMD_SCANCODE:
        ok = freerdp_input_send_keyboard_event(input, (UINT16)((m->b ? KBD_FLAGS_EXTENDED : 0) | (m->c ? 0 : KBD_FLAGS_RELEASE)), (UINT8)m->a);
        break;
      case CMD_UNICODE:
        ok = freerdp_input_send_unicode_keyboard_event(input, m->b ? 0 : KBD_FLAGS_RELEASE, (UINT16)m->a);
        break;
      case CMD_MOUSE:
        ok = freerdp_input_send_mouse_event(input, (UINT16)m->a, (UINT16)m->b, (UINT16)m->c);
        break;
      case CMD_MOUSE_EX:
        ok = freerdp_input_send_extended_mouse_event(input, (UINT16)m->a, (UINT16)m->b, (UINT16)m->c);
        break;
      case CMD_LOCKS:
        ok = freerdp_input_send_synchronize_event(input, m->a);
        break;
      case CMD_RESIZE:
        r->want_w = m->a;
        r->want_h = m->b;
        r->want_scale = m->c;
        send_layout(r);
        break;
      case CMD_CLIPBOARD:
        pthread_mutex_lock(&r->clip_lock);
        free(r->local_text);
        r->local_text = m->text;
        r->local_len = m->len;
        m->text = NULL;
        pthread_mutex_unlock(&r->clip_lock);
        atomic_store(&r->ask_again, false);  // our text is newer than the remote one
        atomic_store(&r->offer_again, false);
        atomic_store(&r->offer_tries, CLIPBOARD_TRIES);
        if (r->clipboard && r->clipboard_ready) (void)send_format_list(r);
        break;
      case CMD_SUPPRESS:
        if (r->suppressed != (bool)m->a) {
          r->suppressed = m->a;
          (void)gdi_send_suppress_output(r->context->gdi, m->a);
        }
        break;
    }
  }
  free_list(list);
  return ok;
}

static xrd_rdp_error classify(xrd_rdp *r, UINT32 code) {
  if (r->certificate_rejected) return XRD_ERR_CERTIFICATE;
  switch (code) {
    case FREERDP_ERROR_CONNECT_CANCELLED: return XRD_ERR_CANCELLED;
    case FREERDP_ERROR_AUTHENTICATION_FAILED:
    case FREERDP_ERROR_CONNECT_LOGON_FAILURE:
    case FREERDP_ERROR_CONNECT_WRONG_PASSWORD:
    case FREERDP_ERROR_CONNECT_ACCESS_DENIED:
    case FREERDP_ERROR_CONNECT_NO_OR_MISSING_CREDENTIALS: return XRD_ERR_AUTH;
    case FREERDP_ERROR_CONNECT_PASSWORD_EXPIRED:
    case FREERDP_ERROR_CONNECT_PASSWORD_CERTAINLY_EXPIRED:
    case FREERDP_ERROR_CONNECT_PASSWORD_MUST_CHANGE:
    case FREERDP_ERROR_CONNECT_ACCOUNT_DISABLED:
    case FREERDP_ERROR_CONNECT_ACCOUNT_RESTRICTION:
    case FREERDP_ERROR_CONNECT_ACCOUNT_LOCKED_OUT:
    case FREERDP_ERROR_CONNECT_ACCOUNT_EXPIRED:
    case FREERDP_ERROR_CONNECT_LOGON_TYPE_NOT_GRANTED: return XRD_ERR_ACCOUNT;
    case FREERDP_ERROR_TLS_CONNECT_FAILED: return XRD_ERR_TLS;
    case FREERDP_ERROR_DNS_ERROR:
    case FREERDP_ERROR_DNS_NAME_NOT_FOUND:
    case FREERDP_ERROR_CONNECT_FAILED:
    case FREERDP_ERROR_CONNECT_TRANSPORT_FAILED: return XRD_ERR_NETWORK;
    default: return XRD_ERR_SERVER;
  }
}

static void *session_main(void *arg) {
  xrd_rdp *r = arg;
  freerdp *instance = r->context->instance;
  bool lost = false;
  UINT64 retry_at = 0;
  bool ok = freerdp_connect(instance);
  while (ok && !atomic_load(&r->stopping) && !freerdp_shall_disconnect_context(r->context)) {
    HANDLE handles[MAXIMUM_WAIT_OBJECTS];
    handles[0] = r->wake;
    DWORD n = freerdp_get_event_handles(r->context, handles + 1, MAXIMUM_WAIT_OBJECTS - 1);
    if (n == 0) { lost = true; break; }
    DWORD status = WaitForMultipleObjects(n + 1, handles, FALSE, retry_at ? 50 : 1000);
    if (status == WAIT_FAILED) { lost = true; break; }
    if (WaitForSingleObject(r->wake, 0) == WAIT_OBJECT_0) {
      ResetEvent(r->wake);
      if (!run_commands(r)) { lost = true; break; }
    }
    if (!freerdp_check_event_handles(r->context)) { lost = true; break; }
    if (!retry_at && (atomic_load(&r->offer_again) || atomic_load(&r->ask_again))) retry_at = GetTickCount64() + CLIPBOARD_RETRY_MS;
    if (retry_at && GetTickCount64() >= retry_at) {
      retry_at = 0;
      if (!retry_clipboard(r)) { lost = true; break; }
    }
    update_stats(r);
  }

  UINT32 code = freerdp_get_last_error(r->context);
  UINT32 info = freerdp_error_info(instance);
  r->fd = -1;
  freerdp_disconnect(instance);

  char text[400];
  if (atomic_load(&r->stopping)) {
    r->cb.state(r->cb.user, XRD_RDP_DISCONNECTED, XRD_ERR_CANCELLED, "");
  } else if (!r->connected) {
    bool unreachable = code == FREERDP_ERROR_CONNECT_FAILED || code == FREERDP_ERROR_CONNECT_TRANSPORT_FAILED;
    if (!unreachable) snprintf(text, sizeof text, "%s", freerdp_get_last_error_string(code));
    else if (r->answered) snprintf(text, sizeof text, "The computer answered, but the connection ended during sign-in (%s). Check the user name, and that this account may use Remote Desktop.", freerdp_get_last_error_name(code));
    else snprintf(text, sizeof text, "No remote desktop server answered. Check the address and the port, and that Remote Desktop is on. For a computer on your own network, also allow XRD in System Settings > Privacy & Security > Local Network.");
    r->cb.state(r->cb.user, XRD_RDP_FAILED, classify(r, code), text);
  } else if (info == ERRINFO_LOGOFF_BY_USER || info == ERRINFO_RPC_INITIATED_DISCONNECT ||
             info == ERRINFO_RPC_INITIATED_LOGOFF || info == ERRINFO_DISCONNECTED_BY_OTHER_CONNECTION) {
    snprintf(text, sizeof text, "%s", freerdp_get_error_info_string(info));
    r->cb.state(r->cb.user, XRD_RDP_DISCONNECTED, XRD_ERR_SERVER, text);
  } else {
    if (info != ERRINFO_SUCCESS) snprintf(text, sizeof text, "%s", freerdp_get_error_info_string(info));
    else snprintf(text, sizeof text, "%s", lost ? "The connection was lost" : "The remote computer ended the session");
    r->cb.state(r->cb.user, XRD_RDP_DISCONNECTED, lost && info == ERRINFO_SUCCESS ? XRD_ERR_NETWORK : XRD_ERR_SERVER, text);
  }
  return NULL;
}

static BOOL context_new(freerdp *instance, rdpContext *context) {
  (void)context;
  instance->PreConnect = on_pre_connect;
  instance->PostConnect = on_post_connect;
  instance->PostDisconnect = on_post_disconnect;
  instance->AuthenticateEx = on_authenticate;
  instance->VerifyX509Certificate = on_certificate;
  return TRUE;
}

static void context_free(freerdp *instance, rdpContext *context) { (void)instance; (void)context; }

static bool configure(rdpSettings *s, const xrd_rdp_config *c) {
#define B(key, value) if (!freerdp_settings_set_bool(s, FreeRDP_##key, (value) ? TRUE : FALSE)) return false
#define U(key, value) if (!freerdp_settings_set_uint32(s, FreeRDP_##key, (value))) return false
#define S(key, value) if (!freerdp_settings_set_string(s, FreeRDP_##key, (value))) return false
  S(ServerHostname, c->host);
  U(ServerPort, c->port);
  S(Username, c->username ? c->username : "");
  S(Password, c->password ? c->password : "");
  if (c->domain && *c->domain) S(Domain, c->domain);
  U(DesktopWidth, c->width & ~1u);
  U(DesktopHeight, c->height);
  if (c->scale_percent > 100) { U(DesktopScaleFactor, c->scale_percent); U(DeviceScaleFactor, 100); }
  U(ColorDepth, c->color_depth);
  U(TcpConnectTimeout, c->connect_timeout_ms);
  if (c->keyboard_layout) U(KeyboardLayout, c->keyboard_layout);

  // Every certificate goes through on_certificate, which asks XRD's own trust store.
  B(ExternalCertificateManagement, true);
  B(IgnoreCertificate, false);
  B(AutoAcceptCertificate, false);
  // Never fall back to the old RDP encryption: it cannot prove who the server is.
  B(NlaSecurity, true);
  B(TlsSecurity, true);
  B(RdpSecurity, false);
  B(NegotiateSecurityLayer, true);
  B(AutoLogonEnabled, c->password && *c->password);

  B(SoftwareGdi, true);
  B(FastPathInput, true);
  B(FastPathOutput, true);
  B(CompressionEnabled, true);
  B(UnicodeInput, true);
  B(NetworkAutoDetect, true);
  B(SupportHeartbeatPdu, true);
  B(AutoReconnectionEnabled, false);  // XRD reconnects itself, the same way for both protocols

  bool best = c->quality >= 3, low = c->quality <= 0;
  U(ConnectionType, low ? CONNECTION_TYPE_BROADBAND_LOW : c->quality == 1 ? CONNECTION_TYPE_AUTODETECT : CONNECTION_TYPE_LAN);
  B(DisableWallpaper, low);
  B(DisableFullWindowDrag, low);
  B(DisableMenuAnims, c->quality <= 1);
  B(DisableThemes, false);
  B(AllowFontSmoothing, !low);
  B(AllowDesktopComposition, !low);
  freerdp_performance_flags_make(s);

  bool gfx = c->graphics_pipeline && c->color_depth == 32;
  B(SupportGraphicsPipeline, gfx);
  B(RemoteFxCodec, c->color_depth == 32);
  B(NSCodec, c->color_depth == 32);
  B(GfxH264, gfx && c->h264);
  B(GfxAVC444, gfx && c->h264 && !low);
  B(GfxAVC444v2, gfx && c->h264 && !low);
  B(GfxProgressive, gfx && !best);
  B(GfxProgressiveV2, gfx && !best);
  B(GfxSmallCache, false);
  B(GfxThinClient, low);

  B(RedirectClipboard, c->clipboard);
  B(AudioPlayback, c->audio);
  B(RemoteConsoleAudio, false);
  B(SupportDisplayControl, c->dynamic_resolution);
  B(DynamicResolutionUpdate, c->dynamic_resolution);
  B(SupportDynamicChannels, true);

  if (c->drive_path && *c->drive_path) {
    const char *args[] = {c->drive_name, c->drive_path};
    RDPDR_DEVICE *d = freerdp_device_new(RDPDR_DTYP_FILESYSTEM, 2, args);
    if (!d || !freerdp_device_collection_add(s, d)) return false;
    B(DeviceRedirection, true);
  }
  return true;
#undef B
#undef U
#undef S
}

static void silence_logs(void) {
  // FreeRDP logs can name hosts and users, so only failures of the library itself are kept.
  const char *level = getenv("XRD_RDP_LOG");
  if (level) WLog_SetStringLogLevel(WLog_GetRoot(), level);
  else WLog_SetLogLevel(WLog_GetRoot(), WLOG_FATAL);
}

xrd_rdp *xrd_rdp_start(const xrd_rdp_config *config, const xrd_rdp_callbacks *callbacks) {
  static pthread_once_t once = PTHREAD_ONCE_INIT;
  pthread_once(&once, silence_logs);

  xrd_rdp *r = calloc(1, sizeof *r);
  if (!r) return NULL;
  r->cb = *callbacks;

  r->fd = -1;
  r->stats.rtt_ms = -1;
  pthread_mutex_init(&r->queue_lock, NULL);
  pthread_mutex_init(&r->stats_lock, NULL);
  pthread_mutex_init(&r->clip_lock, NULL);
  r->wake = CreateEvent(NULL, TRUE, FALSE, NULL);

  RDP_CLIENT_ENTRY_POINTS entry = {0};
  entry.Size = sizeof entry;
  entry.Version = RDP_CLIENT_INTERFACE_VERSION;
  entry.ContextSize = sizeof(xrd_context);
  entry.ClientNew = context_new;
  entry.ClientFree = context_free;
  r->context = r->wake ? freerdp_client_context_new(&entry) : NULL;
  if (r->context) {
    ((xrd_context *)r->context)->owner = r;
    if (configure(r->context->settings, config) && pthread_create(&r->thread, NULL, session_main, r) == 0) return r;
    freerdp_client_context_free(r->context);
  }
  if (r->wake) CloseHandle(r->wake);
  pthread_mutex_destroy(&r->queue_lock);
  pthread_mutex_destroy(&r->stats_lock);
  pthread_mutex_destroy(&r->clip_lock);
  free(r);
  return NULL;
}

void xrd_rdp_stop(xrd_rdp *r) {
  if (!r) return;
  atomic_store(&r->stopping, true);
  freerdp_abort_connect_context(r->context);
  SetEvent(r->wake);
  pthread_join(r->thread, NULL);
  freerdp_client_context_free(r->context);
  CloseHandle(r->wake);
  free_list(r->head);
  if (r->local_text) memset(r->local_text, 0, r->local_len);
  free(r->local_text);
  pthread_mutex_destroy(&r->queue_lock);
  pthread_mutex_destroy(&r->stats_lock);
  pthread_mutex_destroy(&r->clip_lock);
  free(r);
}

void xrd_rdp_scancode(xrd_rdp *r, uint32_t code, bool extended, bool down) { push(r, CMD_SCANCODE, code, extended, down, NULL, 0); }
void xrd_rdp_unicode(xrd_rdp *r, uint16_t unit, bool down) { push(r, CMD_UNICODE, unit, down, 0, NULL, 0); }
void xrd_rdp_mouse(xrd_rdp *r, uint16_t flags, uint16_t x, uint16_t y) { push(r, CMD_MOUSE, flags, x, y, NULL, 0); }
void xrd_rdp_mouse_extended(xrd_rdp *r, uint16_t flags, uint16_t x, uint16_t y) { push(r, CMD_MOUSE_EX, flags, x, y, NULL, 0); }
void xrd_rdp_sync_locks(xrd_rdp *r, bool caps, bool num) {
  push(r, CMD_LOCKS, (caps ? KBD_SYNC_CAPS_LOCK : 0) | (num ? KBD_SYNC_NUM_LOCK : 0), 0, 0, NULL, 0);
}
void xrd_rdp_resize(xrd_rdp *r, uint32_t w, uint32_t h, uint32_t scale) { push(r, CMD_RESIZE, w, h, scale, NULL, 0); }
void xrd_rdp_suppress_output(xrd_rdp *r, bool suppress) { push(r, CMD_SUPPRESS, suppress, 0, 0, NULL, 0); }

void xrd_rdp_set_clipboard(xrd_rdp *r, const char *utf8, size_t len) {
  if (len > CLIPBOARD_LIMIT) return;
  char *copy = malloc(len + 1);
  if (!copy) return;
  memcpy(copy, utf8, len);
  copy[len] = 0;
  push(r, CMD_CLIPBOARD, 0, 0, 0, copy, len);
}

void xrd_rdp_get_stats(xrd_rdp *r, xrd_rdp_stats *out) {
  pthread_mutex_lock(&r->stats_lock);
  *out = r->stats;
  pthread_mutex_unlock(&r->stats_lock);
}

const char *xrd_rdp_backend_version(void) { return FREERDP_VERSION_FULL; }

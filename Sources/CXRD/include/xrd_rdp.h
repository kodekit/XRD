// A small RDP session API on top of FreeRDP. Each session owns one thread; every callback runs on it.
#ifndef XRD_RDP_H
#define XRD_RDP_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct xrd_rdp xrd_rdp;

typedef enum { XRD_RDP_CONNECTED = 1, XRD_RDP_DISCONNECTED = 2, XRD_RDP_FAILED = 3 } xrd_rdp_state;
typedef enum {
  XRD_ERR_NONE = 0, XRD_ERR_NETWORK = 1, XRD_ERR_AUTH = 2, XRD_ERR_CERTIFICATE = 3, XRD_ERR_SERVER = 4,
  XRD_ERR_CANCELLED = 5, XRD_ERR_ACCOUNT = 6, XRD_ERR_TLS = 7
} xrd_rdp_error;

typedef struct {
  const char *host;
  uint16_t port;
  const char *username, *password, *domain;
  uint32_t width, height;     // remote pixels
  uint32_t scale_percent;     // 100...500, remote desktop scale factor
  uint32_t color_depth;       // 16, 24 or 32
  int quality;                // 0 low, 1 balanced, 2 high, 3 best
  bool graphics_pipeline;     // RDPGFX; without it the session uses classic bitmap updates
  bool h264;                  // offer H.264 (AVC420/AVC444) in the graphics pipeline
  bool dynamic_resolution;
  bool clipboard;
  bool audio;
  uint32_t keyboard_layout;   // Windows layout id, 0 = server default
  const char *drive_name, *drive_path;  // shared folder, NULL = none
  uint32_t connect_timeout_ms;
} xrd_rdp_config;

typedef struct {
  uint64_t bytes_in, bytes_out;
  double rtt_ms;              // -1 = unknown
  uint32_t bandwidth_kbps;    // 0 = the server has not measured it
  uint32_t gfx_version;       // 0 = no graphics pipeline
  uint64_t avc_frames, progressive_frames, remotefx_frames;
} xrd_rdp_stats;

typedef struct {
  void *user;
  void (*state)(void *user, xrd_rdp_state state, xrd_rdp_error error, const char *message);
  // Return true to continue. fingerprint: SHA-256 as lower-case hex with colons.
  bool (*certificate)(void *user, const char *fingerprint, const char *subject);
  void (*resize)(void *user, uint32_t width, uint32_t height);
  // pixels is the whole BGRX frame; only the given rectangle changed. Valid during the call.
  void (*frame)(void *user, const uint8_t *pixels, uint32_t stride, uint32_t x, uint32_t y, uint32_t w, uint32_t h);
  // Premultiplied BGRA. NULL pixels: hidden = true hides the pointer, false restores the default one.
  void (*cursor)(void *user, const uint8_t *pixels, uint32_t w, uint32_t h, uint32_t hot_x, uint32_t hot_y, bool hidden);
  void (*clipboard_ready)(void *user);
  void (*clipboard_text)(void *user, const char *utf8, size_t len);
  void (*display_control)(void *user);  // the server accepts resolution changes
} xrd_rdp_callbacks;

// Copies everything it needs from config. Starts connecting at once.
xrd_rdp *xrd_rdp_start(const xrd_rdp_config *config, const xrd_rdp_callbacks *callbacks);
// Aborts, waits for the thread and frees. Do not call it from a callback.
void xrd_rdp_stop(xrd_rdp *r);

// The calls below only queue work, from any thread.
void xrd_rdp_scancode(xrd_rdp *r, uint32_t scancode, bool extended, bool down);
void xrd_rdp_unicode(xrd_rdp *r, uint16_t code_unit, bool down);
void xrd_rdp_mouse(xrd_rdp *r, uint16_t flags, uint16_t x, uint16_t y);
void xrd_rdp_mouse_extended(xrd_rdp *r, uint16_t flags, uint16_t x, uint16_t y);
void xrd_rdp_sync_locks(xrd_rdp *r, bool caps, bool num);
void xrd_rdp_resize(xrd_rdp *r, uint32_t width, uint32_t height, uint32_t scale_percent);
// Offers text to the remote clipboard. The bytes are kept until replaced or the session ends.
void xrd_rdp_set_clipboard(xrd_rdp *r, const char *utf8, size_t len);
// Stops (or resumes) screen updates, for example while the window is hidden.
void xrd_rdp_suppress_output(xrd_rdp *r, bool suppress);
void xrd_rdp_get_stats(xrd_rdp *r, xrd_rdp_stats *out);
const char *xrd_rdp_backend_version(void);
#endif

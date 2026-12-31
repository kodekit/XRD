// TCP/TLS stream and the few crypto primitives the VNC client needs.
#ifndef XRD_NET_H
#define XRD_NET_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct xrd_stream xrd_stream;

xrd_stream *xrd_stream_new(void);
// Blocks for up to timeout_ms. Returns 0, or -1 with a short message in err.
int xrd_stream_connect(xrd_stream *s, const char *host, uint16_t port, int timeout_ms, char *err, size_t errlen);
// Starts TLS. anonymous=true offers only anonymous Diffie-Hellman suites (VeNCrypt "TLS*").
// Otherwise the caller must check xrd_stream_fingerprint before it sends any secret.
int xrd_stream_start_tls(xrd_stream *s, bool anonymous, const char *server_name, int timeout_ms, char *err, size_t errlen);
// SHA-256 of the peer certificate as lower-case hex with colons (95 characters + NUL). False without a certificate.
bool xrd_stream_fingerprint(xrd_stream *s, char out[96]);
// Returns bytes read, 0 at end of stream, -1 on error or cancel, -2 on timeout (timeout_ms < 0 waits forever).
long xrd_stream_read(xrd_stream *s, void *buf, size_t len, int timeout_ms);
int xrd_stream_write(xrd_stream *s, const void *buf, size_t len);
// Wakes every blocked call. Safe from any thread, and more than once.
void xrd_stream_cancel(xrd_stream *s);
// Smoothed round-trip time that the kernel measured, in milliseconds. -1 if unknown.
double xrd_stream_rtt_ms(xrd_stream *s);
// Only after every other call on s has returned.
void xrd_stream_free(xrd_stream *s);

double xrd_socket_rtt_ms(int fd);

// VNC authentication: DES-encrypts the 16-byte challenge with the bit-reversed password.
bool xrd_vnc_des(const char *password, const uint8_t challenge[16], uint8_t out[16]);
// Apple Remote Desktop authentication (security type 30). username/password are cut at 63 bytes.
// public_out and prime are key_len bytes; credentials_out is 128 bytes.
bool xrd_ard_auth(uint16_t generator, const uint8_t *prime, const uint8_t *server_public, size_t key_len,
                  const char *username, const char *password, uint8_t *public_out, uint8_t credentials_out[128]);
bool xrd_random(uint8_t *out, size_t len);

typedef struct xrd_inflate xrd_inflate;
xrd_inflate *xrd_inflate_new(void);
void xrd_inflate_reset(xrd_inflate *z);
// Decompresses all of `in` into out. Returns the bytes written, or -1 if the data is bad or needs more than cap.
long xrd_inflate_run(xrd_inflate *z, const uint8_t *in, size_t in_len, uint8_t *out, size_t cap);
void xrd_inflate_free(xrd_inflate *z);
// One-shot zlib compression. Returns the size, or -1.
long xrd_deflate(const uint8_t *in, size_t in_len, uint8_t *out, size_t cap, bool finish);
#endif

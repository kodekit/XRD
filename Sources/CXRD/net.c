#ifndef __APPLE__
#define _GNU_SOURCE
#endif
#include "xrd_net.h"

#include <errno.h>
#include <fcntl.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
#include <zlib.h>

#include <openssl/bn.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/rand.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>

struct xrd_stream {
  int fd;
  int wake[2];
  atomic_bool cancelled;
  SSL_CTX *ctx;
  SSL *ssl;
  pthread_mutex_t lock;        // guards ssl: OpenSSL does not allow a read and a write at once
  pthread_mutex_t write_lock;  // keeps whole messages together
};

static int64_t now_ms(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static void set_error(char *err, size_t len, const char *text) {
  if (err && len) snprintf(err, len, "%s", text);
}

static bool nonblocking(int fd) {
  int flags = fcntl(fd, F_GETFL, 0);
  return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0;
}

xrd_stream *xrd_stream_new(void) {
  xrd_stream *s = calloc(1, sizeof *s);
  if (!s) return NULL;
  s->fd = -1;
  if (pipe(s->wake) != 0) { free(s); return NULL; }
  nonblocking(s->wake[0]);
  nonblocking(s->wake[1]);
  pthread_mutex_init(&s->lock, NULL);
  pthread_mutex_init(&s->write_lock, NULL);
  return s;
}

void xrd_stream_cancel(xrd_stream *s) {
  if (atomic_exchange(&s->cancelled, true)) return;
  // The byte is never read, so the pipe stays readable for every later wait too.
  ssize_t n = write(s->wake[1], "x", 1);
  (void)n;
}

void xrd_stream_free(xrd_stream *s) {
  if (!s) return;
  if (s->ssl) SSL_free(s->ssl);
  if (s->ctx) SSL_CTX_free(s->ctx);
  if (s->fd >= 0) close(s->fd);
  close(s->wake[0]);
  close(s->wake[1]);
  pthread_mutex_destroy(&s->lock);
  pthread_mutex_destroy(&s->write_lock);
  free(s);
}

// 1 ready, 0 timeout, -1 cancelled or failed
static int wait_fd(xrd_stream *s, int fd, short events, int timeout_ms) {
  int64_t end = timeout_ms < 0 ? 0 : now_ms() + timeout_ms;
  for (;;) {
    if (atomic_load(&s->cancelled)) return -1;
    struct pollfd p[2] = {{.fd = fd, .events = events}, {.fd = s->wake[0], .events = POLLIN}};
    int left = -1;
    if (timeout_ms >= 0) {
      int64_t d = end - now_ms();
      left = d > 0 ? (int)d : 0;
    }
    int n = poll(p, 2, left);
    if (n < 0) {
      if (errno == EINTR) continue;
      return -1;
    }
    if (n == 0) return 0;
    if (p[1].revents) return -1;
    if (p[0].revents) return 1;
  }
}

int xrd_stream_connect(xrd_stream *s, const char *host, uint16_t port, int timeout_ms, char *err, size_t errlen) {
  char service[8];
  snprintf(service, sizeof service, "%u", port);
  struct addrinfo hints = {.ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM}, *list = NULL;
  int rc = getaddrinfo(host, service, &hints, &list);
  if (rc != 0) {
    char text[200];
    snprintf(text, sizeof text, "Could not find the host (%s)", gai_strerror(rc));
    set_error(err, errlen, text);
    return -1;
  }
  int count = 0;
  for (struct addrinfo *a = list; a; a = a->ai_next) count++;
  set_error(err, errlen, "The connection timed out");
  int64_t end = now_ms() + timeout_ms;
  for (struct addrinfo *a = list; a; a = a->ai_next, count--) {
    int64_t left = end - now_ms();
    if (left <= 0 || atomic_load(&s->cancelled)) break;
    // Share the time left between the remaining addresses, so a dead one cannot use it all.
    int slice = (int)(left / count);
    int fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
    if (fd < 0) continue;
    int one = 1;
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof one);
    if (!nonblocking(fd)) { close(fd); continue; }
    int e = 0;
    if (connect(fd, a->ai_addr, a->ai_addrlen) != 0) {
      e = errno;
      if (e == EINPROGRESS) {
        int ready = wait_fd(s, fd, POLLOUT, slice);
        if (ready == 1) {
          socklen_t len = sizeof e;
          if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &e, &len) != 0) e = errno;
        } else {
          e = ETIMEDOUT;
        }
      }
    }
    if (e == 0) {
      s->fd = fd;
      freeaddrinfo(list);
      return 0;
    }
    close(fd);
    set_error(err, errlen, e == ETIMEDOUT ? "The connection timed out" : strerror(e));
  }
  freeaddrinfo(list);
  if (atomic_load(&s->cancelled)) set_error(err, errlen, "Cancelled");
  return -1;
}

int xrd_stream_start_tls(xrd_stream *s, bool anonymous, const char *server_name, int timeout_ms, char *err, size_t errlen) {
  s->ctx = SSL_CTX_new(TLS_client_method());
  if (!s->ctx) { set_error(err, errlen, "TLS is not available"); return -1; }
  SSL_CTX_set_min_proto_version(s->ctx, TLS1_2_VERSION);
  SSL_CTX_set_verify(s->ctx, SSL_VERIFY_NONE, NULL);  // the caller pins the certificate instead
  if (anonymous) {
    SSL_CTX_set_max_proto_version(s->ctx, TLS1_2_VERSION);  // TLS 1.3 has no anonymous suites
    SSL_CTX_set_security_level(s->ctx, 0);
    SSL_CTX_set_cipher_list(s->ctx, "aNULL:!eNULL:!LOW:!EXP:!RC4:!3DES:@STRENGTH");
  }
  s->ssl = SSL_new(s->ctx);
  if (!s->ssl || SSL_set_fd(s->ssl, s->fd) != 1) { set_error(err, errlen, "TLS is not available"); return -1; }
  if (server_name) {
    struct in6_addr tmp;
    if (inet_pton(AF_INET, server_name, &tmp) != 1 && inet_pton(AF_INET6, server_name, &tmp) != 1)
      SSL_set_tlsext_host_name(s->ssl, server_name);
  }
  int64_t end = now_ms() + timeout_ms;
  for (;;) {
    ERR_clear_error();
    int rc = SSL_connect(s->ssl);
    if (rc == 1) return 0;
    int e = SSL_get_error(s->ssl, rc);
    if (e != SSL_ERROR_WANT_READ && e != SSL_ERROR_WANT_WRITE) {
      const char *reason = ERR_reason_error_string(ERR_peek_last_error());
      char text[200];
      snprintf(text, sizeof text, "TLS negotiation failed (%s)", reason ? reason : "connection closed");
      set_error(err, errlen, text);
      return -1;
    }
    int64_t left = end - now_ms();
    if (left <= 0 || wait_fd(s, s->fd, e == SSL_ERROR_WANT_READ ? POLLIN : POLLOUT, (int)left) != 1) {
      set_error(err, errlen, "TLS negotiation timed out");
      return -1;
    }
  }
}

static void hex_fingerprint(const unsigned char *md, unsigned n, char out[96]) {
  out[0] = 0;
  for (unsigned i = 0; i < n && i < 32; i++) snprintf(out + i * 3, 4, i + 1 < n ? "%02x:" : "%02x", md[i]);
}

bool xrd_stream_fingerprint(xrd_stream *s, char out[96]) {
  X509 *cert = s->ssl ? SSL_get1_peer_certificate(s->ssl) : NULL;
  if (!cert) return false;
  unsigned char md[EVP_MAX_MD_SIZE];
  unsigned n = 0;
  int ok = X509_digest(cert, EVP_sha256(), md, &n);
  X509_free(cert);
  if (!ok || n != 32) return false;
  hex_fingerprint(md, n, out);
  return true;
}

long xrd_stream_read(xrd_stream *s, void *buf, size_t len, int timeout_ms) {
  if (len > 1 << 20) len = 1 << 20;
  int64_t end = timeout_ms < 0 ? 0 : now_ms() + timeout_ms;
  for (;;) {
    if (atomic_load(&s->cancelled)) return -1;
    short want = POLLIN;
    if (s->ssl) {
      pthread_mutex_lock(&s->lock);
      ERR_clear_error();
      int n = SSL_read(s->ssl, buf, (int)len);
      int e = n > 0 ? 0 : SSL_get_error(s->ssl, n);
      pthread_mutex_unlock(&s->lock);
      if (n > 0) return n;
      if (e == SSL_ERROR_ZERO_RETURN) return 0;
      if (e == SSL_ERROR_WANT_WRITE) want = POLLOUT;
      else if (e != SSL_ERROR_WANT_READ) return -1;
    } else {
      ssize_t n = recv(s->fd, buf, len, 0);
      if (n >= 0) return n;
      if (errno == EINTR) continue;
      if (errno != EAGAIN && errno != EWOULDBLOCK) return -1;
    }
    int left = -1;
    if (timeout_ms >= 0) {
      int64_t d = end - now_ms();
      left = d > 0 ? (int)d : 0;
    }
    int ready = wait_fd(s, s->fd, want, left);
    if (ready == 0) return -2;
    if (ready < 0) return -1;
  }
}

#define WRITE_STALL_MS 20000

int xrd_stream_write(xrd_stream *s, const void *buf, size_t len) {
  const uint8_t *p = buf;
  int result = 0;
  pthread_mutex_lock(&s->write_lock);
  while (len) {
    if (atomic_load(&s->cancelled)) { result = -1; break; }
    short want = POLLOUT;
    size_t chunk = len > 65536 ? 65536 : len;
    if (s->ssl) {
      pthread_mutex_lock(&s->lock);
      ERR_clear_error();
      int n = SSL_write(s->ssl, p, (int)chunk);
      int e = n > 0 ? 0 : SSL_get_error(s->ssl, n);
      pthread_mutex_unlock(&s->lock);
      if (n > 0) { p += n; len -= (size_t)n; continue; }
      if (e == SSL_ERROR_WANT_READ) want = POLLIN;
      else if (e != SSL_ERROR_WANT_WRITE) { result = -1; break; }
    } else {
#ifdef MSG_NOSIGNAL
      ssize_t n = send(s->fd, p, chunk, MSG_NOSIGNAL);
#else
      ssize_t n = send(s->fd, p, chunk, 0);
#endif
      if (n >= 0) { p += n; len -= (size_t)n; continue; }
      if (errno == EINTR) continue;
      if (errno != EAGAIN && errno != EWOULDBLOCK) { result = -1; break; }
    }
    if (wait_fd(s, s->fd, want, WRITE_STALL_MS) != 1) { result = -1; break; }
  }
  pthread_mutex_unlock(&s->write_lock);
  return result;
}

double xrd_socket_rtt_ms(int fd) {
  if (fd < 0) return -1;
#ifdef __APPLE__
  struct tcp_connection_info info;
  socklen_t len = sizeof info;
  if (getsockopt(fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &len) != 0 || info.tcpi_srtt == 0) return -1;
  return info.tcpi_srtt;
#else
  struct tcp_info info;
  socklen_t len = sizeof info;
  if (getsockopt(fd, IPPROTO_TCP, TCP_INFO, &info, &len) != 0 || info.tcpi_rtt == 0) return -1;
  return info.tcpi_rtt / 1000.0;
#endif
}

double xrd_stream_rtt_ms(xrd_stream *s) { return xrd_socket_rtt_ms(s->fd); }

bool xrd_random(uint8_t *out, size_t len) { return len <= INT32_MAX && RAND_bytes(out, (int)len) == 1; }

// Single DES exists only for the RFB "VNC Authentication" challenge, which no server lets us avoid.
// It is written out here because OpenSSL 3 moved DES to a provider that static builds do not carry.
static const uint8_t IP_[64] = {58,50,42,34,26,18,10,2,60,52,44,36,28,20,12,4,62,54,46,38,30,22,14,6,64,56,48,40,32,24,16,8,
  57,49,41,33,25,17,9,1,59,51,43,35,27,19,11,3,61,53,45,37,29,21,13,5,63,55,47,39,31,23,15,7};
static const uint8_t FP_[64] = {40,8,48,16,56,24,64,32,39,7,47,15,55,23,63,31,38,6,46,14,54,22,62,30,37,5,45,13,53,21,61,29,
  36,4,44,12,52,20,60,28,35,3,43,11,51,19,59,27,34,2,42,10,50,18,58,26,33,1,41,9,49,17,57,25};
static const uint8_t E_[48] = {32,1,2,3,4,5,4,5,6,7,8,9,8,9,10,11,12,13,12,13,14,15,16,17,16,17,18,19,20,21,20,21,22,23,24,25,
  24,25,26,27,28,29,28,29,30,31,32,1};
static const uint8_t P_[32] = {16,7,20,21,29,12,28,17,1,15,23,26,5,18,31,10,2,8,24,14,32,27,3,9,19,13,30,6,22,11,4,25};
static const uint8_t PC1[56] = {57,49,41,33,25,17,9,1,58,50,42,34,26,18,10,2,59,51,43,35,27,19,11,3,60,52,44,36,
  63,55,47,39,31,23,15,7,62,54,46,38,30,22,14,6,61,53,45,37,29,21,13,5,28,20,12,4};
static const uint8_t PC2[48] = {14,17,11,24,1,5,3,28,15,6,21,10,23,19,12,4,26,8,16,7,27,20,13,2,41,52,31,37,47,55,30,40,
  51,45,33,48,44,49,39,56,34,53,46,42,50,36,29,32};
static const uint8_t SH[16] = {1,1,2,2,2,2,2,2,1,2,2,2,2,2,2,1};
static const uint8_t S_[8][64] = {
  {14,4,13,1,2,15,11,8,3,10,6,12,5,9,0,7,0,15,7,4,14,2,13,1,10,6,12,11,9,5,3,8,4,1,14,8,13,6,2,11,15,12,9,7,3,10,5,0,15,12,8,2,4,9,1,7,5,11,3,14,10,0,6,13},
  {15,1,8,14,6,11,3,4,9,7,2,13,12,0,5,10,3,13,4,7,15,2,8,14,12,0,1,10,6,9,11,5,0,14,7,11,10,4,13,1,5,8,12,6,9,3,2,15,13,8,10,1,3,15,4,2,11,6,7,12,0,5,14,9},
  {10,0,9,14,6,3,15,5,1,13,12,7,11,4,2,8,13,7,0,9,3,4,6,10,2,8,5,14,12,11,15,1,13,6,4,9,8,15,3,0,11,1,2,12,5,10,14,7,1,10,13,0,6,9,8,7,4,15,14,3,11,5,2,12},
  {7,13,14,3,0,6,9,10,1,2,8,5,11,12,4,15,13,8,11,5,6,15,0,3,4,7,2,12,1,10,14,9,10,6,9,0,12,11,7,13,15,1,3,14,5,2,8,4,3,15,0,6,10,1,13,8,9,4,5,11,12,7,2,14},
  {2,12,4,1,7,10,11,6,8,5,3,15,13,0,14,9,14,11,2,12,4,7,13,1,5,0,15,10,3,9,8,6,4,2,1,11,10,13,7,8,15,9,12,5,6,3,0,14,11,8,12,7,1,14,2,13,6,15,0,9,10,4,5,3},
  {12,1,10,15,9,2,6,8,0,13,3,4,14,7,5,11,10,15,4,2,7,12,9,5,6,1,13,14,0,11,3,8,9,14,15,5,2,8,12,3,7,0,4,10,1,13,11,6,4,3,2,12,9,5,15,10,11,14,1,7,6,0,8,13},
  {4,11,2,14,15,0,8,13,3,12,9,7,5,10,6,1,13,0,11,7,4,9,1,10,14,3,5,12,2,15,8,6,1,4,11,13,12,3,7,14,10,15,6,8,0,5,9,2,6,11,13,8,1,4,10,7,9,5,0,15,14,2,3,12},
  {13,2,8,4,6,15,11,1,10,9,3,14,5,0,12,7,1,15,13,8,10,3,7,4,12,5,6,11,0,14,9,2,7,11,4,1,9,12,14,2,0,6,10,13,15,3,5,8,2,1,14,7,4,10,8,13,15,12,9,0,3,5,6,11}};

static uint64_t permute(uint64_t v, int in_bits, const uint8_t *table, int out_bits) {
  uint64_t r = 0;
  for (int i = 0; i < out_bits; i++) r = (r << 1) | ((v >> (in_bits - table[i])) & 1);
  return r;
}

static uint64_t des_encrypt(uint64_t key, uint64_t block) {
  uint64_t k = permute(key, 64, PC1, 56);
  uint32_t c = (uint32_t)(k >> 28), d = (uint32_t)(k & 0xfffffff);
  uint64_t b = permute(block, 64, IP_, 64);
  uint32_t l = (uint32_t)(b >> 32), r = (uint32_t)b;
  for (int i = 0; i < 16; i++) {
    c = ((c << SH[i]) | (c >> (28 - SH[i]))) & 0xfffffff;
    d = ((d << SH[i]) | (d >> (28 - SH[i]))) & 0xfffffff;
    uint64_t x = permute(r, 32, E_, 48) ^ permute(((uint64_t)c << 28) | d, 56, PC2, 48);
    uint32_t f = 0;
    for (int j = 0; j < 8; j++) {
      unsigned six = (unsigned)(x >> (42 - 6 * j)) & 63;
      unsigned row = ((six >> 4) & 2) | (six & 1), col = (six >> 1) & 15;
      f = (f << 4) | S_[j][row * 16 + col];
    }
    uint32_t next = l ^ (uint32_t)permute(f, 32, P_, 32);
    l = r;
    r = next;
  }
  return permute(((uint64_t)r << 32) | l, 64, FP_, 64);
}

bool xrd_vnc_des(const char *password, const uint8_t challenge[16], uint8_t out[16]) {
  uint64_t key = 0;
  size_t n = strlen(password);
  for (size_t i = 0; i < 8; i++) {
    uint8_t c = i < n ? (uint8_t)password[i] : 0, rev = 0;
    for (int bit = 0; bit < 8; bit++) if (c & (1 << bit)) rev |= (uint8_t)(0x80 >> bit);
    key = (key << 8) | rev;
  }
  for (int block = 0; block < 2; block++) {
    uint64_t v = 0;
    for (int i = 0; i < 8; i++) v = (v << 8) | challenge[block * 8 + i];
    v = des_encrypt(key, v);
    for (int i = 7; i >= 0; i--, v >>= 8) out[block * 8 + i] = (uint8_t)v;
  }
  OPENSSL_cleanse(&key, sizeof key);
  return true;
}

bool xrd_ard_auth(uint16_t generator, const uint8_t *prime, const uint8_t *server_public, size_t key_len,
                  const char *username, const char *password, uint8_t *public_out, uint8_t credentials_out[128]) {
  if (key_len < 16 || key_len > 1024) return false;
  bool ok = false;
  uint8_t priv_bytes[1024], secret[1024], digest[16], plain[128];
  BN_CTX *bc = BN_CTX_new();
  BIGNUM *g = BN_new(), *p = BN_bin2bn(prime, (int)key_len, NULL), *peer = BN_bin2bn(server_public, (int)key_len, NULL);
  BIGNUM *priv = NULL, *pub = BN_new(), *shared = BN_new(), *limit = NULL;
  EVP_CIPHER_CTX *cipher = EVP_CIPHER_CTX_new();
  if (!bc || !g || !p || !peer || !pub || !shared || !cipher) goto end;
  limit = BN_dup(p);
  // A public key of 0, 1 or p-1 would make the shared secret known to everybody.
  if (!limit || !BN_is_odd(p) || !BN_sub_word(limit, 1) || BN_is_zero(peer) || BN_is_one(peer) || BN_cmp(peer, limit) >= 0) goto end;
  if (RAND_bytes(priv_bytes, (int)key_len) != 1 || !(priv = BN_bin2bn(priv_bytes, (int)key_len, NULL))) goto end;
  BN_set_flags(priv, BN_FLG_CONSTTIME);
  if (!BN_set_word(g, generator) || !BN_mod_exp(pub, g, priv, p, bc) || !BN_mod_exp(shared, peer, priv, p, bc)) goto end;
  if (BN_bn2binpad(pub, public_out, (int)key_len) < 0 || BN_bn2binpad(shared, secret, (int)key_len) < 0) goto end;
  unsigned dn = 0;
  if (!EVP_Digest(secret, key_len, digest, &dn, EVP_md5(), NULL)) goto end;
  if (RAND_bytes(plain, sizeof plain) != 1) goto end;
  snprintf((char *)plain, 64, "%s", username);
  snprintf((char *)plain + 64, 64, "%s", password);
  int n = 0, tail = 0;
  if (!EVP_EncryptInit_ex(cipher, EVP_aes_128_ecb(), NULL, digest, NULL)) goto end;
  EVP_CIPHER_CTX_set_padding(cipher, 0);
  if (!EVP_EncryptUpdate(cipher, credentials_out, &n, plain, sizeof plain) ||
      !EVP_EncryptFinal_ex(cipher, credentials_out + n, &tail)) goto end;
  ok = n + tail == 128;
end:
  OPENSSL_cleanse(priv_bytes, sizeof priv_bytes);
  OPENSSL_cleanse(secret, sizeof secret);
  OPENSSL_cleanse(digest, sizeof digest);
  OPENSSL_cleanse(plain, sizeof plain);
  EVP_CIPHER_CTX_free(cipher);
  BN_free(g); BN_free(p); BN_free(peer); BN_free(pub); BN_free(limit);
  BN_clear_free(priv); BN_clear_free(shared);
  BN_CTX_free(bc);
  return ok;
}

struct xrd_inflate { z_stream z; };

xrd_inflate *xrd_inflate_new(void) {
  xrd_inflate *z = calloc(1, sizeof *z);
  if (z && inflateInit(&z->z) != Z_OK) { free(z); return NULL; }
  return z;
}

void xrd_inflate_reset(xrd_inflate *z) { inflateReset(&z->z); }

long xrd_inflate_run(xrd_inflate *z, const uint8_t *in, size_t in_len, uint8_t *out, size_t cap) {
  if (in_len > UINT32_MAX || cap > UINT32_MAX) return -1;
  z->z.next_in = (Bytef *)in;
  z->z.avail_in = (uInt)in_len;
  z->z.next_out = out;
  z->z.avail_out = (uInt)cap;
  while (z->z.avail_in) {
    int rc = inflate(&z->z, Z_SYNC_FLUSH);
    if (rc == Z_STREAM_END) break;
    if (rc != Z_OK || (z->z.avail_out == 0 && z->z.avail_in)) return -1;
  }
  return (long)(cap - z->z.avail_out);
}

void xrd_inflate_free(xrd_inflate *z) {
  if (!z) return;
  inflateEnd(&z->z);
  free(z);
}

long xrd_deflate(const uint8_t *in, size_t in_len, uint8_t *out, size_t cap, bool finish) {
  z_stream z = {0};
  if (in_len > UINT32_MAX || cap > UINT32_MAX || deflateInit(&z, Z_DEFAULT_COMPRESSION) != Z_OK) return -1;
  z.next_in = (Bytef *)in;
  z.avail_in = (uInt)in_len;
  z.next_out = out;
  z.avail_out = (uInt)cap;
  int r = deflate(&z, finish ? Z_FINISH : Z_SYNC_FLUSH);
  bool ok = finish ? r == Z_STREAM_END : r == Z_OK && z.avail_in == 0 && z.avail_out > 0;
  long n = (long)z.total_out;
  deflateEnd(&z);
  return ok ? n : -1;
}

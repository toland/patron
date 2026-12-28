/* Form encoding with no Ruby in it, so that fuzz/form_encode_fuzz.c can run the very code the
 * extension does. Keys and values come out escaped the way curl_easy_escape() does it: the RFC 3986
 * unreserved bytes as they are, everything else as an uppercase %XX. */
#ifndef PATRON_FORM_ENCODE_H
#define PATRON_FORM_ENCODE_H

#include <limits.h>

typedef struct {
  const unsigned char *ptr;
  long len;
} patron_bytes;

/* Hands out the key (index 2 * i) and the value (index 2 * i + 1) of pair i. It is called again
 * for the write after the measuring, so the pointers may change in between, the lengths not. */
typedef patron_bytes (*patron_form_piece)(void *ctx, long index);

static const char patron_form_unreserved[256] = {
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,  /* 0x00 */
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,  /* 0x10 */
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0,  /* 0x20 */
  1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0,  /* 0x30 */
  0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,  /* 0x40 */
  1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 1,  /* 0x50 */
  0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,  /* 0x60 */
  1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 1, 0,  /* 0x70 */
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,  /* 0x80 */
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,  /* 0x90 */
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,  /* 0xA0 */
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,  /* 0xB0 */
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,  /* 0xC0 */
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,  /* 0xD0 */
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,  /* 0xE0 */
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,  /* 0xF0 */
};

/* -1 when the escaped length does not fit in a long */
static inline long patron_form_escaped_length(patron_bytes b) {
  long i, escaped = 0;

  for (i = 0; i < b.len; i++) escaped += !patron_form_unreserved[b.ptr[i]];
  if (escaped > (LONG_MAX - b.len) / 2) return -1;
  return b.len + 2 * escaped;
}

static inline char *patron_form_escape_into(char *out, patron_bytes b) {
  static const char hex[] = "0123456789ABCDEF";
  long i;

  for (i = 0; i < b.len; i++) {
    unsigned char c = b.ptr[i];
    if (patron_form_unreserved[c]) {
      *out++ = (char)c;
    } else {
      *out++ = '%';
      *out++ = hex[c >> 4];
      *out++ = hex[c & 15];
    }
  }
  return out;
}

/* The length of "key=value&key=value" for `count` pairs, or -1 when it does not fit in a long */
static inline long patron_form_length(patron_form_piece piece, void *ctx, long count) {
  long i, n, total = 0;

  if (count <= 0) return 0;
  if (count > LONG_MAX / 2) return -1;
  for (i = 0; i < 2 * count; i++) {
    n = patron_form_escaped_length(piece(ctx, i));
    if (n < 0 || n > LONG_MAX - 1 - total) return -1;
    total += n + 1; /* the "=" after a key, or the "&" after a value */
  }
  return total - 1; /* no "&" after the last value */
}

/* Writes the pairs into `out`, which has room for patron_form_length() bytes, and returns where it
 * stopped: out + patron_form_length() */
static inline char *patron_form_write(char *out, patron_form_piece piece, void *ctx, long count) {
  long i;

  for (i = 0; i < count; i++) {
    if (i > 0) *out++ = '&';
    out = patron_form_escape_into(out, piece(ctx, 2 * i));
    *out++ = '=';
    out = patron_form_escape_into(out, piece(ctx, 2 * i + 1));
  }
  return out;
}

#endif

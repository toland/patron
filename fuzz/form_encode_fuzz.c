/* libFuzzer harness for ext/patron/form_encode.h, the form encoder Patron::Util.form_encode runs.
 *
 *   rake fuzz                       # 60 seconds, or FUZZ_SECONDS=600 rake fuzz
 *
 * The input is split into pairs, each piece a length byte and that many bytes. The encoding of them
 * is checked against what it must be:
 *
 * - exactly as long as patron_form_length() said, which is what the extension allocates
 * - only unreserved bytes, "%", "=" and "&", with two uppercase hex digits after every "%"
 * - byte for byte what a plain reference encoder, and libcurl's curl_easy_escape(), make of it
 * - decoding back into the very pieces it was made from
 *
 * AddressSanitizer guards the allocation: the output buffer is exactly the measured length, so a
 * write past it is a crash rather than a quiet overrun. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <curl/curl.h>

#include "../ext/patron/form_encode.h"

#define MAX_PIECES 64

struct pieces {
  patron_bytes piece[MAX_PIECES];
  long count; /* always even: a key and a value per pair */
};

static patron_bytes get_piece(void *ctx, long index) {
  return ((struct pieces *)ctx)->piece[index];
}

static void fail(const char *what) {
  fprintf(stderr, "form_encode_fuzz: %s\n", what);
  abort();
}

static int is_unreserved(unsigned char c) {
  return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
         c == '-' || c == '.' || c == '_' || c == '~';
}

static int hex_value(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1; /* lowercase hex would be a bug too: curl writes uppercase */
}

/* Escapes one piece the slow, obvious way, independently of the header */
static char *reference_escape(char *out, patron_bytes b) {
  long i;

  for (i = 0; i < b.len; i++) {
    if (is_unreserved(b.ptr[i])) {
      *out++ = (char)b.ptr[i];
    } else {
      out += snprintf(out, 4, "%%%02X", b.ptr[i]);
    }
  }
  return out;
}

/* Decodes the next piece of `encoded` up to `stop` and checks it is `expected` */
static const char *check_decodes_to(const char *p, const char *end, char stop, patron_bytes expected) {
  long n = 0;

  while (p < end && *p != stop) {
    unsigned char c;
    if (*p == '%') {
      int hi, lo;
      if (end - p < 3) fail("a % without two digits after it");
      hi = hex_value(p[1]);
      lo = hex_value(p[2]);
      if (hi < 0 || lo < 0) fail("a % not followed by two uppercase hex digits");
      c = (unsigned char)(hi * 16 + lo);
      if (is_unreserved(c)) fail("an unreserved byte was escaped");
      p += 3;
    } else {
      c = (unsigned char)*p;
      if (!is_unreserved(c)) fail("a reserved byte went through unescaped");
      p++;
    }
    if (n >= expected.len || expected.ptr[n] != c) fail("the encoding does not decode to its input");
    n++;
  }
  if (n != expected.len) fail("the encoding decodes to a shorter piece than its input");
  return p;
}

static void split(const unsigned char *data, size_t size, struct pieces *ps) {
  size_t at = 0;

  ps->count = 0;
  while (at < size && ps->count < MAX_PIECES) {
    size_t len = data[at++];
    if (len > size - at) len = size - at;
    ps->piece[ps->count].ptr = data + at;
    ps->piece[ps->count].len = (long)len;
    ps->count++;
    at += len;
  }
  if (ps->count % 2) { /* a key without a value gets an empty one */
    ps->piece[ps->count].ptr = data + size;
    ps->piece[ps->count].len = 0;
    ps->count++;
  }
}

int LLVMFuzzerTestOneInput(const unsigned char *data, size_t size) {
  struct pieces ps;
  long pairs, length, i;
  char *out, *end, *reference, *ref_end;
  const char *p;

  split(data, size, &ps);
  pairs = ps.count / 2;
  length = patron_form_length(get_piece, &ps, pairs);
  if (length < 0) fail("patron_form_length overflowed on a small input");

  /* Exactly the measured size: one byte more written is an ASan crash */
  out = malloc(length > 0 ? (size_t)length : 1);
  end = patron_form_write(out, get_piece, &ps, pairs);
  if (end != out + length) fail("wrote a different length than was measured");

  reference = malloc((size_t)size * 3 + (size_t)ps.count + 1);
  ref_end = reference;
  for (i = 0; i < pairs; i++) {
    if (i > 0) *ref_end++ = '&';
    ref_end = reference_escape(ref_end, ps.piece[2 * i]);
    *ref_end++ = '=';
    ref_end = reference_escape(ref_end, ps.piece[2 * i + 1]);
  }
  if (ref_end - reference != length || memcmp(out, reference, (size_t)length) != 0) {
    fail("differs from the reference encoder");
  }

  p = out;
  for (i = 0; i < pairs; i++) {
    if (i > 0) {
      if (*p != '&') fail("pairs are not separated by &");
      p++;
    }
    p = check_decodes_to(p, end, '=', ps.piece[2 * i]);
    if (p >= end || *p != '=') fail("a key is not followed by =");
    p = check_decodes_to(p + 1, end, '&', ps.piece[2 * i + 1]);
  }
  if (p != end) fail("bytes left over after the last pair");

  for (i = 0; i < ps.count; i++) {
    char *curl, *ours;
    long n;

    /* A length of 0 makes curl_easy_escape() strlen() the piece, which has no NUL after it */
    if (ps.piece[i].len == 0) continue;
    curl = curl_easy_escape(NULL, (const char *)ps.piece[i].ptr, (int)ps.piece[i].len);
    n = patron_form_escaped_length(ps.piece[i]);
    ours = malloc((size_t)n + 1);
    patron_form_escape_into(ours, ps.piece[i]);
    ours[n] = '\0';
    if (!curl || strcmp(curl, ours) != 0) fail("differs from curl_easy_escape");
    curl_free(curl);
    free(ours);
  }

  free(reference);
  free(out);
  return 0;
}

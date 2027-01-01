/*
 * Patron: libcurl bindings for Ruby.
 *
 * One Patron::Session owns one CURLM (multi handle), one template easy handle that
 * every request is duplicated from, and one CURLSH that carries cookies, DNS entries
 * and TLS sessions across requests. The multi handle owns the connection cache, which
 * is what gives a Session connection reuse between requests.
 *
 * A request is driven by curl_multi_perform() while holding the GVL, so every libcurl
 * callback (write, header, progress, debug) is ordinary Ruby-safe code, and by
 * curl_multi_poll() with the GVL released. Ruby interrupts the poll through the
 * unblocking function, which calls curl_multi_wakeup(); that is what makes Thread#kill,
 * Thread#raise, Timeout and interpreter exit return promptly from any phase of a
 * transfer, including DNS and connect.
 *
 * The same drive loop serves both shapes of request. A buffered request runs to completion
 * and appends the body to a String. A streamed one (Session#stream) is driven by its consumer:
 * transfer_start runs until the response head is complete, and every transfer_read runs it
 * again until some body bytes have landed in the String the caller handed in. Between two
 * reads the transfer is either paused or simply not driven, so no Ruby code ever runs
 * inside libcurl on behalf of the consumer.
 *
 * Requires Ruby >= 3.3 and libcurl >= 7.81.0.
 */
#include <ruby.h>
#include <ruby/thread.h>
#include <ruby/ractor.h>
#include <ruby/encoding.h>
#include <ruby/io.h>
#include <ruby/fiber/scheduler.h>

#include <stdio.h>
#include <string.h>
#include <time.h>
#include <signal.h>

#include "form_encode.h"
#include <unistd.h>
#include <sys/stat.h>
#include <sys/select.h>
#include <pthread.h>

#include <curl/curl.h>

#if LIBCURL_VERSION_NUM < 0x075100
#error "Patron requires libcurl 7.81.0 or newer"
#endif

#define INTERRUPT_ABORT 1
#define INTERRUPT_DOWNLOAD_OVERFLOW 2
#define INTERRUPT_REWIND_FAILED 3
#define INTERRUPT_CANCELED 4

/* How long one curl_multi_poll() may sleep. libcurl wakes us earlier on socket activity,
 * on its own timers, and on curl_multi_wakeup(); this is only the upper bound. */
#define POLL_TIMEOUT_MS 1000

/* Nothing wakes the poll when a request's cancellation fires, so with one attached we wake
 * ourselves this often to ask it */
#define CANCELLATION_POLL_MS 16

#define BODY_BUFFER_INITIAL_CAPACITY (16 * 1024)
#define HEADER_BUFFER_INITIAL_CAPACITY 1024

static VALUE mPatron;
static VALUE mProxyType;
static VALUE cSession;
static VALUE cRequest;
static VALUE ePatronError;
static VALUE eUnsupportedProtocol;
static VALUE eUnsupportedSSLVersion;
static VALUE eUnsupportedHTTPVersion;
static VALUE eURLFormatError;
static VALUE eHostResolutionError;
static VALUE eConnectionFailed;
static VALUE ePartialFileError;
static VALUE eTimeoutError;
static VALUE eTooManyRedirects;
static VALUE eAborted;
static VALUE eDownloadLimitExceeded;
static VALUE eClientCertificateError;
static VALUE eCertificateVerificationError;
static VALUE eFiberError;
static VALUE mTLSChecks;

/* Frozen, Ractor-shareable lookup tables exposed as Patron::Request::SSL_VERSIONS and
 * Patron::Request::HTTP_VERSIONS: version name => libcurl constant. */
static VALUE hSSLVersions;
static VALUE hHTTPVersions;

#define REQUEST_ATTRIBUTES(X) \
  X(action) X(action_name) X(headers) X(url) X(timeout) X(connect_timeout) \
  X(dns_cache_timeout) X(low_speed_time) X(low_speed_limit) X(max_redirects) \
  X(proxy) X(proxy_type) X(no_proxy) X(credentials) X(auth_type) X(ignore_content_length) \
  X(insecure) X(ssl_version) X(http_version) X(ssl_cert) X(ssl_cert_type) \
  X(ssl_key) X(ssl_key_password) X(cert_bundle_path) X(buffer_size) X(download_byte_limit) \
  X(progress_callback) X(automatic_content_encoding) X(force_ipv4) \
  X(upload_data) X(file_name) X(multipart) X(read_timeout) X(verify_hostname) \
  X(cert_directory_path) X(client_cert) X(client_key) X(cert_bundle) X(cert_store) X(ciphers) \
  X(cancellation) X(connect_to_entries)

#define DECLARE_ID(name) static ID id_##name;
REQUEST_ATTRIBUTES(DECLARE_ID)
#undef DECLARE_ID

static ID id_to_path, id_to_s, id_response_class, id_default_response_charset;
static ID id_read, id_readpartial, id_size, id_pos, id_seek, id_rewind;
static ID id_get, id_post, id_put, id_patch, id_delete, id_head, id_trace;
static ID id_ivar_curl_code, id_raise, id_verify_connection, id_canceled_p, id_call;
static ID id_url_kw, id_status_kw, id_redirect_count_kw, id_header_data_kw, id_body_kw,
          id_default_charset_kw, id_timings_kw;

struct patron_session {
  /* Lives as long as the Session object */
  VALUE self;                         /* back-pointer for write barriers, never marked */
  CURLM *multi;                       /* the multi handle of the transfer at hand: default_multi or store_multi */
  CURLM *default_multi;
  CURLM *store_multi;                 /* cert_store transfers only, so their connections are never shared; made on first use */
  CURL *base;                         /* template; every request is a curl_easy_duphandle() of it */
  CURLSH *share;
  pthread_mutex_t share_locks[CURL_LOCK_DATA_LAST];
  pid_t pid;                          /* handles must not be reused across fork() */
  VALUE debug_io;                     /* IO receiving CURLOPT_VERBOSE output, or nil */
  VALUE socket_ios;                   /* fd => IO wrapping one of libcurl's sockets, for the Fiber scheduler */

  /* Per request, torn down in cleanup() */
  CURL *easy;
  curl_mime *mime;
  struct curl_slist *headers;
  struct curl_slist *connect_to;
  FILE *request_body_file;
  curl_off_t request_content_length;  /* from a Content-Length request header, or -1 */
  int request_transfer_encoding;      /* whether the request headers carry a Transfer-Encoding */
  curl_off_t upload_io_origin;        /* position of upload_io when the request started */
  int upload_io_partial;              /* whether upload_io gets #readpartial rather than #read */
  char error_buf[CURL_ERROR_SIZE];
  curl_off_t download_byte_limit;
  VALUE progress_proc;
  VALUE cancellation;                 /* the request's, asked #canceled? (or #call) between waits, or nil */
  VALUE upload_data;                  /* pinned while libcurl reads it through CURLOPT_POSTFIELDS */
  VALUE mime_values;                  /* frozen Strings the multipart fields are read from, or nil */
  VALUE header_buf;                   /* binary String receiving the raw headers */
  VALUE body_buf;                     /* binary String receiving the body, or nil when downloading to a file */
  VALUE upload_io;                    /* object responding to #read the body is streamed from, or nil */
  VALUE upload_buf;                   /* String upload_io reads into, copied into libcurl's buffer */

  /* Per request, the state the drive loop and the streaming primitives share */
  int streaming;                      /* the body goes to read_buf instead of body_buf */
  int paused;                         /* body_write_cb answered CURL_WRITEFUNC_PAUSE */
  int head_complete;                  /* the final response head is in header_buf */
  int done;                           /* CURLMSG_DONE was seen, `result` holds its code */
  int read_timed_out;
  int connected;                      /* the connection (and TLS) is up, read_timeout runs from here */
  int connect_only;                   /* only connect and shake hands, for the server's certificates */
  int fresh_connection;               /* a socket was opened since the last prereq_cb */
  int verify_hostname_off;            /* with cert_store: verify_hostname is false */
  VALUE cert_store;                   /* the OpenSSL::X509::Store verifying every connection, or nil */
  CURLcode result;
  long head_length;                   /* header_buf bytes up to head-complete; trailers follow */
  long overflow_pos;                  /* bytes at the start of overflow handed out already */
  long read_limit;                    /* length read_buf may grow to, -1 for unbounded */
  double read_timeout;                /* seconds allowed between two deliveries, 0 for none */
  double last_activity;               /* monotonic seconds of the last delivery */
  curl_off_t last_ulnow;              /* request body bytes sent as of the last progress call */
  VALUE read_buf;                     /* the caller's String, set only during transfer_read */
  VALUE overflow;                     /* body bytes that did not fit in read_buf, for the next read */
  VALUE owner;                        /* the Fiber that started the transfer */
  VALUE owner_thread;                 /* and its Thread */
  int in_scheduler_wait;              /* the owner is parked in the Fiber scheduler by wait_with_scheduler() */

  /* A callback may not let a Ruby exception unwind through libcurl's frames. The tag and
   * errinfo are parked here, the transfer is aborted, and perform() re-raises afterwards. */
  int pending_tag;
  VALUE pending_errinfo;

  volatile sig_atomic_t interrupt;
  volatile sig_atomic_t busy;
};

/*----------------------------------------------------------------------------*/
/* TypedData                                                                  */

static void session_free(void *ptr) {
  struct patron_session *s = ptr;
  int i;

  /* A stream abandoned with its Fiber is still in flight here. No Ruby may run from this
   * point on, and debug_cb would write to an IO that may have been collected already. */
  s->debug_io = Qnil;
  if (s->easy) {
    curl_easy_setopt(s->easy, CURLOPT_VERBOSE, 0L);
    curl_easy_setopt(s->easy, CURLOPT_NOPROGRESS, 1L);
    if (s->multi) curl_multi_remove_handle(s->multi, s->easy);
    curl_easy_cleanup(s->easy);
  }
  if (s->mime) curl_mime_free(s->mime);
  if (s->headers) curl_slist_free_all(s->headers);
  if (s->connect_to) curl_slist_free_all(s->connect_to);
  if (s->request_body_file) fclose(s->request_body_file);
  if (s->default_multi) curl_multi_cleanup(s->default_multi);
  if (s->store_multi) curl_multi_cleanup(s->store_multi);
  if (s->base) curl_easy_cleanup(s->base);
  if (s->share) curl_share_cleanup(s->share);
  for (i = 0; i < CURL_LOCK_DATA_LAST; i++) pthread_mutex_destroy(&s->share_locks[i]);
  ruby_xfree(s);
}

static void session_mark(void *ptr) {
  struct patron_session *s = ptr;

  rb_gc_mark_movable(s->debug_io);
  rb_gc_mark_movable(s->socket_ios);
  rb_gc_mark_movable(s->progress_proc);
  rb_gc_mark_movable(s->cancellation);
  rb_gc_mark_movable(s->header_buf);
  rb_gc_mark_movable(s->body_buf);
  rb_gc_mark_movable(s->upload_io);
  rb_gc_mark_movable(s->upload_buf);
  rb_gc_mark_movable(s->mime_values);
  rb_gc_mark_movable(s->pending_errinfo);
  rb_gc_mark_movable(s->read_buf);
  rb_gc_mark_movable(s->overflow);
  rb_gc_mark_movable(s->owner);
  rb_gc_mark_movable(s->owner_thread);
  rb_gc_mark_movable(s->cert_store);
  /* libcurl holds RSTRING_PTR() of this one for the whole transfer, and an embedded
   * String keeps its bytes inside the object slot, so it must not be moved. */
  rb_gc_mark(s->upload_data);
}

static void session_compact(void *ptr) {
  struct patron_session *s = ptr;

  s->debug_io = rb_gc_location(s->debug_io);
  s->socket_ios = rb_gc_location(s->socket_ios);
  s->progress_proc = rb_gc_location(s->progress_proc);
  s->cancellation = rb_gc_location(s->cancellation);
  s->header_buf = rb_gc_location(s->header_buf);
  s->body_buf = rb_gc_location(s->body_buf);
  s->upload_io = rb_gc_location(s->upload_io);
  s->upload_buf = rb_gc_location(s->upload_buf);
  s->mime_values = rb_gc_location(s->mime_values);
  s->pending_errinfo = rb_gc_location(s->pending_errinfo);
  s->read_buf = rb_gc_location(s->read_buf);
  s->overflow = rb_gc_location(s->overflow);
  s->owner = rb_gc_location(s->owner);
  s->owner_thread = rb_gc_location(s->owner_thread);
  s->cert_store = rb_gc_location(s->cert_store);
}

static size_t session_memsize(const void *ptr) {
  /* The Strings account for themselves; libcurl's own allocations are not visible. */
  return sizeof(struct patron_session);
}

/* RUBY_TYPED_EMBEDDABLE is deliberately not used: libcurl keeps pointers into this struct
 * (CURLOPT_XFERINFODATA, CURLOPT_ERRORBUFFER, CURLOPT_DEBUGDATA, the write/header userdata)
 * and an embedded struct moves under compaction. */
static const rb_data_type_t patron_session_data_type = {
  .wrap_struct_name = "Patron::Session",
  .function = {
    .dmark = session_mark,
    .dfree = session_free,
    .dsize = session_memsize,
    .dcompact = session_compact,
  },
  .flags = RUBY_TYPED_WB_PROTECTED | RUBY_TYPED_FREE_IMMEDIATELY
#ifdef RUBY_TYPED_THREAD_SAFE_FREE
           /* dfree only touches handles owned by this object */
           | RUBY_TYPED_THREAD_SAFE_FREE
#endif
  ,
};

/* Every entry point refreshes the back-pointer: the Session object itself may have been
 * moved by compaction since the last call. Within a call it is on the C stack and pinned,
 * which is what makes `s->self` safe to use from the libcurl callbacks. */
static struct patron_session *get_session(VALUE self) {
  struct patron_session *s;
  TypedData_Get_Struct(self, struct patron_session, &patron_session_data_type, s);
  s->self = self;
  return s;
}

#define SESSION_WRITE(s, field, value) RB_OBJ_WRITE((s)->self, &(s)->field, (value))

/*----------------------------------------------------------------------------*/
/* Errors                                                                     */

static VALUE error_class_for(CURLcode code) {
  switch (code) {
    case CURLE_UNSUPPORTED_PROTOCOL:  return eUnsupportedProtocol;
    case CURLE_URL_MALFORMAT:         return eURLFormatError;
    case CURLE_COULDNT_RESOLVE_HOST:  return eHostResolutionError;
    case CURLE_COULDNT_CONNECT:       return eConnectionFailed;
    case CURLE_PARTIAL_FILE:          return ePartialFileError;
    case CURLE_OPERATION_TIMEDOUT:    return eTimeoutError;
    case CURLE_TOO_MANY_REDIRECTS:    return eTooManyRedirects;
    case CURLE_ABORTED_BY_CALLBACK:   return eAborted;
    case CURLE_SSL_CERTPROBLEM:       return eClientCertificateError;
    default:                          return ePatronError;
  }
}

static VALUE build_curl_error(VALUE klass, CURLcode code, const char *message) {
  VALUE exc;

  if (!message || !*message) message = curl_easy_strerror(code);
  exc = rb_exc_new_cstr(klass, message);
  rb_ivar_set(exc, id_ivar_curl_code, INT2NUM((int)code));
  return exc;
}

NORETURN(static void raise_curl_error(VALUE klass, CURLcode code, const char *message));
static void raise_curl_error(VALUE klass, CURLcode code, const char *message) {
  rb_exc_raise(build_curl_error(klass, code, message));
}

/* curl_easy_setopt() only fails for options the installed libcurl cannot honour; that must
 * surface instead of silently running the request with defaults. */
#define setopt_or_raise(handle, option, value) do { \
  CURLcode setopt_rc_ = curl_easy_setopt((handle), (option), (value)); \
  if (setopt_rc_ != CURLE_OK) raise_curl_error(ePatronError, setopt_rc_, NULL); \
} while (0)

/*----------------------------------------------------------------------------*/
/* Deferred exceptions from inside libcurl callbacks                          */

static void park_exception(struct patron_session *s, int tag) {
  if (s->pending_tag) return;
  s->pending_tag = tag;
  SESSION_WRITE(s, pending_errinfo, rb_errinfo());
  s->interrupt = INTERRUPT_ABORT;
}

/* A raise can be re-raised as such. A throw or a Thread#kill leaves a non-exception in
 * errinfo, which rb_set_errinfo refuses, so those jump by tag and rely on errinfo being
 * untouched since the callback parked it (nothing in between rescues). */
NORETURN(static void reraise_parked(struct patron_session *s));
static void reraise_parked(struct patron_session *s) {
  int tag = s->pending_tag;
  VALUE errinfo = s->pending_errinfo;

  s->pending_tag = 0;
  SESSION_WRITE(s, pending_errinfo, Qnil);
  if (RB_TYPE_P(errinfo, T_OBJECT) && rb_obj_is_kind_of(errinfo, rb_eException)) rb_exc_raise(errinfo);
  rb_jump_tag(tag);
}

/* An exception made here rather than raised by Ruby code, parked the same way */
#define PARKED_RAISE 6 /* Ruby's TAG_RAISE; reraise_parked() raises the exception itself */
static void park_error(struct patron_session *s, VALUE exc) {
  if (s->pending_tag) return;
  s->pending_tag = PARKED_RAISE;
  SESSION_WRITE(s, pending_errinfo, exc);
  s->interrupt = INTERRUPT_ABORT;
}

/*----------------------------------------------------------------------------*/
/* libcurl callbacks. All of them run with the GVL held, from curl_multi_perform(). */

struct append_args {
  VALUE str;
  const char *ptr;
  size_t len;
};

static VALUE append_protected(VALUE arg) {
  struct append_args *a = (struct append_args *)arg;
  rb_str_cat(a->str, a->ptr, (long)a->len);
  return Qnil;
}

static size_t append_to_string(struct patron_session *s, VALUE str, const char *ptr, size_t len) {
  struct append_args args = { str, ptr, len };
  int tag = 0;

  rb_protect(append_protected, (VALUE)&args, &tag);
  if (tag) {
    park_exception(s, tag);
    return 0;
  }
  return len;
}

static double monotonic_now(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void mark_head_complete(struct patron_session *s) {
  if (s->head_complete) return;
  s->head_complete = 1;
  s->head_length = NIL_P(s->header_buf) ? 0 : RSTRING_LEN(s->header_buf);
}

/* libcurl drops the bodies of the redirects it follows and 1xx responses have none, so the
 * first body byte always belongs to the final response: the head is complete by then.
 *
 * A streamed transfer writes into the caller's String, and only during transfer_read. What does
 * not fit goes to the overflow buffer, which the next read hands out first. Outside of
 * transfer_read there is no String to write to, so the transfer pauses without taking anything,
 * and libcurl delivers those bytes again after curl_easy_pause(CURLPAUSE_CONT).
 *
 * The callback never pauses during transfer_read. libcurl 8.10 and later fail the transfer
 * ("Failed writing received data") when it pauses again while libcurl hands over bytes it held
 * back during a pause, and taking a delivery in part leads straight there. */
static size_t body_write_cb(char *ptr, size_t size, size_t nmemb, void *userdata) {
  struct patron_session *s = userdata;
  size_t len = size * nmemb;
  size_t room = 0, n;
  long cur;

  mark_head_complete(s);
  s->connected = 1;
  s->last_activity = monotonic_now();
  if (!s->streaming) return append_to_string(s, s->body_buf, ptr, len);

  if (NIL_P(s->read_buf)) {
    s->paused = 1;
    return CURL_WRITEFUNC_PAUSE;
  }

  /* Bytes already waiting in the overflow go out first, so these go after them */
  if (NIL_P(s->overflow) || RSTRING_LEN(s->overflow) == s->overflow_pos) {
    cur = RSTRING_LEN(s->read_buf);
    if (s->read_limit < 0) {
      room = len;
    } else if (s->read_limit > cur) {
      room = (size_t)(s->read_limit - cur);
    }
    n = len < room ? len : room;
    if (n) {
      if (append_to_string(s, s->read_buf, ptr, n) != n) return 0;
    }
    ptr += n;
    len -= n;
    if (!len) return size * nmemb;
  }

  if (NIL_P(s->overflow)) SESSION_WRITE(s, overflow, rb_str_buf_new((long)len));
  if (append_to_string(s, s->overflow, ptr, len) != len) return 0;
  return size * nmemb;
}

/* The early head-complete trigger: the blank line ending a 2xx head. A 2xx is never followed
 * or retried, so nothing else can come before its body, and a long-poll or an event stream
 * gets its head before the first event. 3xx, 401 and 407 wait for the first body byte. */
static size_t header_write_cb(char *ptr, size_t size, size_t nmemb, void *userdata) {
  struct patron_session *s = userdata;
  size_t len = size * nmemb;
  size_t written = append_to_string(s, s->header_buf, ptr, len);

  s->connected = 1;
  s->last_activity = monotonic_now();
  if (!s->head_complete && ((len == 2 && ptr[0] == '\r' && ptr[1] == '\n') || (len == 1 && ptr[0] == '\n'))) {
    long code = 0;
    curl_easy_getinfo(s->easy, CURLINFO_RESPONSE_CODE, &code);
    if (code >= 200 && code < 300) mark_head_complete(s);
  }
  return written;
}

static size_t file_read_cb(char *buffer, size_t size, size_t nitems, void *userdata) {
  struct patron_session *s = userdata;
  if (s->interrupt) return CURL_READFUNC_ABORT;
  return fread(buffer, 1, size * nitems, s->request_body_file);
}

/* Same as io_seek_cb(): a failed rewind has to fail the request, not empty the body */
static int file_seek_cb(void *userdata, curl_off_t offset, int origin) {
  struct patron_session *s = userdata;

  if (fseeko(s->request_body_file, (off_t)offset, origin) == 0) return CURL_SEEKFUNC_OK;
  s->interrupt = INTERRUPT_REWIND_FAILED;
  return CURL_SEEKFUNC_FAIL;
}

struct io_read_args {
  struct patron_session *s;
  size_t len;
};

static VALUE io_readpartial(VALUE arg) {
  struct io_read_args *a = (struct io_read_args *)arg;
  VALUE argv[2] = { SIZET2NUM(a->len), a->s->upload_buf };
  return rb_funcallv(a->s->upload_io, id_readpartial, 2, argv);
}

static VALUE io_readpartial_eof(VALUE arg, VALUE err) {
  return Qnil;
}

static VALUE io_read_protected(VALUE arg) {
  struct io_read_args *a = (struct io_read_args *)arg;
  struct patron_session *s = a->s;
  VALUE argv[2] = { SIZET2NUM(a->len), s->upload_buf };
  VALUE chunk;

  if (s->upload_io_partial) {
    chunk = rb_rescue2(io_readpartial, arg, io_readpartial_eof, Qnil, rb_eEOFError, (VALUE)0);
  } else {
    chunk = rb_funcallv(s->upload_io, id_read, 2, argv);
  }

  if (NIL_P(chunk)) return Qnil;
  StringValue(chunk);
  /* A readable that ignores the length would overflow libcurl's buffer */
  if ((size_t)RSTRING_LEN(chunk) > a->len) {
    raise_curl_error(ePatronError, CURLE_READ_ERROR, "The request body #read returned more bytes than asked for");
  }
  return chunk;
}

/* Streams the body from upload_io. #readpartial(len, buf), or #read(len, buf) when there is
 * no #readpartial, reads into upload_buf, which is then copied into libcurl's buffer: Ruby
 * cannot be handed memory it does not own. #read on a pipe or a socket waits for all of `len`
 * (libcurl asks for 64KB), #readpartial returns what the writer has written so far, and ends
 * with an EOFError rather than nil. Under a Fiber scheduler a blocking read yields to it like
 * any other IO in the fiber. */
static size_t io_read_cb(char *buffer, size_t size, size_t nitems, void *userdata) {
  struct patron_session *s = userdata;
  struct io_read_args args = { s, size * nitems };
  int tag = 0;
  VALUE chunk;

  if (s->interrupt) return CURL_READFUNC_ABORT;
  chunk = rb_protect(io_read_protected, (VALUE)&args, &tag);
  if (tag) {
    park_exception(s, tag);
    return CURL_READFUNC_ABORT;
  }
  if (NIL_P(chunk)) return 0;
  memcpy(buffer, RSTRING_PTR(chunk), (size_t)RSTRING_LEN(chunk));
  return (size_t)RSTRING_LEN(chunk);
}

struct io_seek_args {
  struct patron_session *s;
  curl_off_t offset;
  int origin;
};

/* IO::SEEK_SET and friends are the C SEEK_* values, so origin passes through as-is */
static VALUE io_seek_protected(VALUE arg) {
  struct io_seek_args *a = (struct io_seek_args *)arg;
  VALUE io = a->s->upload_io;

  if (rb_respond_to(io, id_seek)) {
    VALUE argv[2] = { OFFT2NUM(a->offset), INT2FIX(a->origin) };
    rb_funcallv(io, id_seek, 2, argv);
    return Qtrue;
  }
  /* Zlib::GzipReader and friends can only start over */
  if (a->origin == SEEK_SET && a->offset == 0 && rb_respond_to(io, id_rewind)) {
    rb_funcallv(io, id_rewind, 0, NULL);
    return Qtrue;
  }
  return Qfalse;
}

/* libcurl rewinds the body when it has to send it again: a 307/308 redirect, an auth
 * round-trip. A pipe has #seek but raises ESPIPE, which only means "cannot seek".
 * libcurl 8.7 logs a failed rewind and then follows the redirect with an empty body
 * anyway, so we abort the transfer ourselves rather than trust it to. */
static int io_seek_cb(void *userdata, curl_off_t offset, int origin) {
  struct patron_session *s = userdata;
  struct io_seek_args args = { s, offset, origin };
  int tag = 0;
  VALUE seeked;

  if (origin == SEEK_SET) args.offset += s->upload_io_origin;
  seeked = rb_protect(io_seek_protected, (VALUE)&args, &tag);
  if (tag) {
    VALUE err = rb_errinfo();
    if (rb_obj_is_kind_of(err, rb_eSystemCallError) || rb_obj_is_kind_of(err, rb_eIOError)) {
      rb_set_errinfo(Qnil);
      seeked = Qfalse;
    } else {
      park_exception(s, tag);
      return CURL_SEEKFUNC_FAIL;
    }
  }
  if (RTEST(seeked)) return CURL_SEEKFUNC_OK;
  s->interrupt = INTERRUPT_REWIND_FAILED;
  return CURL_SEEKFUNC_CANTSEEK;
}

struct progress_args {
  struct patron_session *s;
  curl_off_t dltotal, dlnow, ultotal, ulnow;
};

static VALUE progress_protected(VALUE arg) {
  struct progress_args *a = (struct progress_args *)arg;
  VALUE argv[4] = { LL2NUM(a->dltotal), LL2NUM(a->dlnow), LL2NUM(a->ultotal), LL2NUM(a->ulnow) };
  return rb_proc_call_with_block(a->s->progress_proc, 4, argv, Qnil);
}

/* Non-zero return aborts the transfer with CURLE_ABORTED_BY_CALLBACK. */
static int xferinfo_cb(void *userdata, curl_off_t dltotal, curl_off_t dlnow, curl_off_t ultotal, curl_off_t ulnow) {
  struct patron_session *s = userdata;

  if (s->interrupt) return 1;

  /* Sending the request body is progress too: a large upload must not run into read_timeout,
   * which bounds the wait for the server. A body sent again after a 307 starts over from 0. */
  if (ulnow != s->last_ulnow) {
    s->last_ulnow = ulnow;
    s->last_activity = monotonic_now();
  }

  if (s->download_byte_limit > 0 && (dltotal > s->download_byte_limit || dlnow > s->download_byte_limit)) {
    s->interrupt = INTERRUPT_DOWNLOAD_OVERFLOW;
    return 1;
  }

  if (!NIL_P(s->progress_proc)) {
    struct progress_args args = { s, dltotal, dlnow, ultotal, ulnow };
    int tag = 0;
    VALUE result = rb_protect(progress_protected, (VALUE)&args, &tag);

    if (tag) {
      park_exception(s, tag);
      return 1;
    }
    /* Only an explicit false aborts; a callback that happens to end in nil keeps going. */
    if (result == Qfalse) {
      s->interrupt = INTERRUPT_ABORT;
      return 1;
    }
  }
  return 0;
}

/* The certificates the server presented, as PEM Strings, the server's own first. libcurl
 * reports each one as a list of "Name:value" fields, of which "Cert:" holds the PEM. */
static VALUE certificates_from_certinfo(struct patron_session *s) {
  struct curl_certinfo *certinfo = NULL;
  VALUE certificates = rb_ary_new();
  int i;

  if (curl_easy_getinfo(s->easy, CURLINFO_CERTINFO, &certinfo) != CURLE_OK || !certinfo) return certificates;

  for (i = 0; i < certinfo->num_of_certs; i++) {
    struct curl_slist *field;
    for (field = certinfo->certinfo[i]; field; field = field->next) {
      if (strncmp(field->data, "Cert:", 5) == 0) {
        rb_ary_push(certificates, rb_usascii_str_new_cstr(field->data + 5));
        break;
      }
    }
  }
  return certificates;
}

/* read_timeout bounds the wait for the server, not connecting: connect_timeout does that. Its
 * clock stops whenever libcurl starts on a new connection - a name lookup, a new socket, for the
 * first request or for the next hop of a redirect - and starts again in prereq_cb, once the
 * connection and the TLS handshake on it are up. A reused connection keeps it running. */
static int resolver_start_cb(void *resolver_state, void *reserved, void *userdata) {
  struct patron_session *s = userdata;
  s->connected = 0;
  return 0;
}

static int sockopt_cb(void *userdata, curl_socket_t fd, curlsocktype purpose) {
  struct patron_session *s = userdata;
  s->connected = 0;
  s->fresh_connection = 1;
  return CURL_SOCKOPT_OK;
}

/* Hands the certificates of the connection just made to TLSChecks.verify_connection, with the
 * host the URL of this hop names: the request's own, or where a redirect took it */
static VALUE verify_connection_protected(VALUE ptr) {
  struct patron_session *s = (struct patron_session *)ptr;
  char *effective_url = NULL, *scheme = NULL, *host = NULL, *port = NULL;
  CURLU *url;
  VALUE argv[6];

  curl_easy_getinfo(s->easy, CURLINFO_EFFECTIVE_URL, &effective_url);
  url = curl_url();
  if (url && effective_url && curl_url_set(url, CURLUPART_URL, effective_url, 0) == CURLUE_OK) {
    curl_url_get(url, CURLUPART_SCHEME, &scheme, 0);
    curl_url_get(url, CURLUPART_HOST, &host, 0);
    curl_url_get(url, CURLUPART_PORT, &port, CURLU_DEFAULT_PORT);
  }
  argv[0] = s->cert_store;
  argv[1] = scheme ? rb_str_new_cstr(scheme) : Qnil;
  argv[2] = host ? rb_str_new_cstr(host) : Qnil;
  argv[3] = port ? rb_str_new_cstr(port) : Qnil;
  curl_free(scheme);
  curl_free(host);
  curl_free(port);
  if (url) curl_url_cleanup(url);
  argv[4] = certificates_from_certinfo(s);
  argv[5] = s->verify_hostname_off ? Qfalse : Qtrue;
  return rb_funcallv(mTLSChecks, id_verify_connection, 6, argv);
}

/* Runs once per connection, after it (and TLS on it) is up and before a request goes out on it.
 * With a cert_store libcurl verifies nothing itself, so here the store has to vouch for the
 * certificates of every connection - each hop of a redirect included - or the transfer is
 * aborted before a byte of the request is sent. */
static int prereq_cb(void *userdata, char *primary_ip, char *local_ip, int primary_port, int local_port) {
  struct patron_session *s = userdata;
  int tag = 0;

  s->connected = 1;
  s->last_activity = monotonic_now();
  if (NIL_P(s->cert_store)) return CURL_PREREQFUNC_OK;

  /* A cert_store transfer never reuses a connection: its certificates would be the ones of the hop
   * before. libcurl should not offer one (see set_cert_store_options), this makes sure */
  if (!s->fresh_connection) {
    park_error(s, rb_exc_new_cstr(eCertificateVerificationError,
                                  "libcurl reused a connection, whose certificates cert_store can not verify"));
    return CURL_PREREQFUNC_ABORT;
  }
  s->fresh_connection = 0;

  rb_protect(verify_connection_protected, (VALUE)s, &tag);
  if (tag) {
    park_exception(s, tag);
    return CURL_PREREQFUNC_ABORT;
  }
  return CURL_PREREQFUNC_OK;
}

struct debug_args {
  VALUE io;
  const char *prefix;
  const char *data;
  size_t len;
};

static VALUE debug_protected(VALUE arg) {
  struct debug_args *a = (struct debug_args *)arg;
  VALUE line = rb_str_buf_new((long)(a->len + 2));
  rb_str_cat_cstr(line, a->prefix);
  rb_str_cat(line, a->data, (long)a->len);
  rb_io_write(a->io, line);
  return Qnil;
}

/* Mirrors what libcurl itself prints with CURLOPT_VERBOSE: informational text and the
 * headers in both directions, never the payload. */
static int debug_cb(CURL *handle, curl_infotype type, char *data, size_t len, void *userdata) {
  struct patron_session *s = userdata;
  const char *prefix;
  struct debug_args args;
  int tag = 0;

  if (NIL_P(s->debug_io)) return 0;

  switch (type) {
    case CURLINFO_TEXT:       prefix = "* "; break;
    case CURLINFO_HEADER_IN:  prefix = "< "; break;
    case CURLINFO_HEADER_OUT: prefix = "> "; break;
    default:                  return 0;
  }

  args.io = s->debug_io;
  args.prefix = prefix;
  args.data = data;
  args.len = len;
  rb_protect(debug_protected, (VALUE)&args, &tag);
  if (tag) park_exception(s, tag);
  return 0;
}

static void share_lock_cb(CURL *handle, curl_lock_data data, curl_lock_access access, void *userptr) {
  struct patron_session *s = userptr;
  pthread_mutex_lock(&s->share_locks[data]);
}

static void share_unlock_cb(CURL *handle, curl_lock_data data, void *userptr) {
  struct patron_session *s = userptr;
  pthread_mutex_unlock(&s->share_locks[data]);
}

/*----------------------------------------------------------------------------*/
/* Handle lifecycle                                                           */

static void init_handles(struct patron_session *s) {
  int i;

  for (i = 0; i < CURL_LOCK_DATA_LAST; i++) pthread_mutex_init(&s->share_locks[i], NULL);

  s->share = curl_share_init();
  s->default_multi = curl_multi_init();
  s->store_multi = NULL;
  s->base = curl_easy_init();
  if (!s->share || !s->default_multi || !s->base) {
    if (s->base) curl_easy_cleanup(s->base);
    if (s->default_multi) curl_multi_cleanup(s->default_multi);
    if (s->share) curl_share_cleanup(s->share);
    s->base = NULL; s->default_multi = NULL; s->multi = NULL; s->share = NULL;
    rb_memerror();
  }
  s->multi = s->default_multi;
  s->pid = getpid();

  curl_share_setopt(s->share, CURLSHOPT_LOCKFUNC, share_lock_cb);
  curl_share_setopt(s->share, CURLSHOPT_UNLOCKFUNC, share_unlock_cb);
  curl_share_setopt(s->share, CURLSHOPT_USERDATA, s);
  curl_share_setopt(s->share, CURLSHOPT_SHARE, CURL_LOCK_DATA_COOKIE);
  curl_share_setopt(s->share, CURLSHOPT_SHARE, CURL_LOCK_DATA_DNS);
  curl_share_setopt(s->share, CURLSHOPT_SHARE, CURL_LOCK_DATA_SSL_SESSION);
  curl_share_setopt(s->share, CURLSHOPT_SHARE, CURL_LOCK_DATA_PSL);

  /* The multi handle owns the connection cache. Multiplexing costs nothing with one
   * transfer at a time and is ready for concurrent transfers later. */
  curl_multi_setopt(s->default_multi, CURLMOPT_PIPELINING, CURLPIPE_MULTIPLEX);

  curl_easy_setopt(s->base, CURLOPT_SHARE, s->share);
  curl_easy_setopt(s->base, CURLOPT_WRITEFUNCTION, body_write_cb);
  curl_easy_setopt(s->base, CURLOPT_WRITEDATA, s);
  curl_easy_setopt(s->base, CURLOPT_HEADERFUNCTION, header_write_cb);
  curl_easy_setopt(s->base, CURLOPT_HEADERDATA, s);
  curl_easy_setopt(s->base, CURLOPT_NOSIGNAL, 1L);
  curl_easy_setopt(s->base, CURLOPT_NOPROGRESS, 0L);
  curl_easy_setopt(s->base, CURLOPT_XFERINFOFUNCTION, xferinfo_cb);
  curl_easy_setopt(s->base, CURLOPT_XFERINFODATA, s);
  curl_easy_setopt(s->base, CURLOPT_DEBUGFUNCTION, debug_cb);
  curl_easy_setopt(s->base, CURLOPT_DEBUGDATA, s);
  curl_easy_setopt(s->base, CURLOPT_ERRORBUFFER, s->error_buf);
  curl_easy_setopt(s->base, CURLOPT_RESOLVER_START_FUNCTION, resolver_start_cb);
  curl_easy_setopt(s->base, CURLOPT_RESOLVER_START_DATA, s);
  curl_easy_setopt(s->base, CURLOPT_SOCKOPTFUNCTION, sockopt_cb);
  curl_easy_setopt(s->base, CURLOPT_SOCKOPTDATA, s);
  curl_easy_setopt(s->base, CURLOPT_PREREQFUNCTION, prereq_cb);
  curl_easy_setopt(s->base, CURLOPT_PREREQDATA, s);

  /* Never let a URL or a redirect take us to gopher, smtp, file and friends. */
#if LIBCURL_VERSION_NUM >= 0x075500
  curl_easy_setopt(s->base, CURLOPT_PROTOCOLS_STR, "http,https");
  curl_easy_setopt(s->base, CURLOPT_REDIR_PROTOCOLS_STR, "http,https");
#else
  curl_easy_setopt(s->base, CURLOPT_PROTOCOLS, CURLPROTO_HTTP | CURLPROTO_HTTPS);
  curl_easy_setopt(s->base, CURLOPT_REDIR_PROTOCOLS, CURLPROTO_HTTP | CURLPROTO_HTTPS);
#endif
}

/* A forked child must not use connections it shares with the parent. The inherited
 * handles are abandoned rather than cleaned up, since cleaning up would shut down
 * TLS sessions on sockets the parent is still using. */
static void ensure_handles_for_this_process(struct patron_session *s) {
  if (s->pid == getpid()) return;
  s->multi = NULL;
  s->default_multi = NULL;
  s->store_multi = NULL;
  s->base = NULL;
  s->share = NULL;
  init_handles(s);
  /* Cookie jar and debug settings live on the base handle; the Ruby side re-applies them. */
  rb_funcall(s->self, rb_intern("reapply_base_options"), 0);
}

static VALUE session_alloc(VALUE klass) {
  struct patron_session *s;
  VALUE obj = TypedData_Make_Struct(klass, struct patron_session, &patron_session_data_type, s);

  s->self = obj;
  s->debug_io = Qnil;
  s->socket_ios = Qnil;
  s->progress_proc = Qnil;
  s->cancellation = Qnil;
  s->upload_data = Qnil;
  s->header_buf = Qnil;
  s->body_buf = Qnil;
  s->upload_io = Qnil;
  s->upload_buf = Qnil;
  s->mime_values = Qnil;
  s->request_content_length = -1;
  s->pending_errinfo = Qnil;
  s->read_buf = Qnil;
  s->overflow = Qnil;
  s->owner = Qnil;
  s->owner_thread = Qnil;
  s->cert_store = Qnil;
  s->read_limit = -1;
  init_handles(s);
  return obj;
}

/*----------------------------------------------------------------------------*/
/* Module functions                                                           */

/*
 * Returns the version string of the libcurl in use, e.g. "libcurl/8.7.1 OpenSSL/3.3.0".
 *
 * @return [String]
 */
static VALUE libcurl_version(VALUE klass) {
  return rb_str_new_cstr(curl_version());
}

/*
 * Returns the version of the libcurl Patron was compiled against.
 *
 * @return [Array<Integer>] major, minor and patch
 */
static VALUE libcurl_version_exact(VALUE klass) {
  return rb_ary_new_from_args(3, INT2FIX(LIBCURL_VERSION_MAJOR), INT2FIX(LIBCURL_VERSION_MINOR), INT2FIX(LIBCURL_VERSION_PATCH));
}

/*
 * Describes the libcurl in use at runtime.
 *
 * @return [Hash] `:version`, `:ssl_version`, `:libz_version` Strings (the latter two may be nil)
 *   and `:features`, an Array of Symbols such as `:ssl`, `:http2`, `:http3`, `:asynchdns`, `:threadsafe`
 */
static VALUE libcurl_features(VALUE klass) {
  curl_version_info_data *info = curl_version_info(CURLVERSION_NOW);
  VALUE features = rb_ary_new();
  VALUE result = rb_hash_new();

#define FEATURE(flag, name) if (info->features & (flag)) rb_ary_push(features, ID2SYM(rb_intern(name)))
  FEATURE(CURL_VERSION_SSL, "ssl");
  FEATURE(CURL_VERSION_IPV6, "ipv6");
  FEATURE(CURL_VERSION_LIBZ, "libz");
  FEATURE(CURL_VERSION_ASYNCHDNS, "asynchdns");
  FEATURE(CURL_VERSION_HTTP2, "http2");
  FEATURE(CURL_VERSION_HTTP3, "http3");
  FEATURE(CURL_VERSION_BROTLI, "brotli");
  FEATURE(CURL_VERSION_UNIX_SOCKETS, "unix_sockets");
#ifdef CURL_VERSION_ZSTD
  FEATURE(CURL_VERSION_ZSTD, "zstd");
#endif
#ifdef CURL_VERSION_THREADSAFE
  FEATURE(CURL_VERSION_THREADSAFE, "threadsafe");
#endif
#undef FEATURE

  rb_hash_aset(result, ID2SYM(rb_intern("version")), rb_str_new_cstr(info->version));
  rb_hash_aset(result, ID2SYM(rb_intern("ssl_version")), info->ssl_version ? rb_str_new_cstr(info->ssl_version) : Qnil);
  rb_hash_aset(result, ID2SYM(rb_intern("libz_version")), info->libz_version ? rb_str_new_cstr(info->libz_version) : Qnil);
  rb_hash_aset(result, ID2SYM(rb_intern("features")), features);
  return result;
}

/*
 * URL-escapes a String using libcurl.
 *
 * @param value [String]
 * @return [String] the escaped string
 */
static VALUE session_escape(VALUE self, VALUE value) {
  VALUE string = StringValue(value);
  char *escaped = curl_easy_escape(NULL, RSTRING_PTR(string), rb_long2int(RSTRING_LEN(string)));
  VALUE result;

  if (!escaped) rb_raise(ePatronError, "libcurl could not escape the string");
  result = rb_usascii_str_new_cstr(escaped);
  curl_free(escaped);
  return result;
}

static void form_check_pair(VALUE pair) {
  Check_Type(pair, T_ARRAY);
  if (RARRAY_LEN(pair) != 2) rb_raise(rb_eArgError, "A form pair must be [key, value]");
  Check_Type(RARRAY_AREF(pair, 0), T_STRING);
  Check_Type(RARRAY_AREF(pair, 1), T_STRING);
}

/* `ctx` points at the pairs Array, which is on the C stack and so does not move. The Strings in it
 * may, so their pointers are fetched on every call. */
static patron_bytes form_piece(void *ctx, long index) {
  VALUE str = RARRAY_AREF(RARRAY_AREF(*(VALUE *)ctx, index / 2), index % 2);
  patron_bytes b = { (const unsigned char *)RSTRING_PTR(str), RSTRING_LEN(str) };
  return b;
}

/*
 * Percent-encodes `[key, value]` String pairs into "key=value&key=value", escaping the way
 * {Session.escape} does. The result is sized up front and written once, so a large value costs
 * one allocation of the final size - curl_easy_escape() would malloc a copy per value, which
 * then has to be copied again into a Ruby String.
 *
 * @param pairs [Array<Array(String, String)>]
 * @return [String] US-ASCII
 * @api private
 */
static VALUE util_encode_form_pairs(VALUE self, VALUE pairs) {
  long i, total;
  VALUE result;

  Check_Type(pairs, T_ARRAY);
  for (i = 0; i < RARRAY_LEN(pairs); i++) form_check_pair(RARRAY_AREF(pairs, i));
  total = patron_form_length(form_piece, &pairs, RARRAY_LEN(pairs));
  if (total < 0) rb_raise(rb_eArgError, "The form is too large to encode");

  /* Allocating may run the GC, which may move the Strings but does not change them, and no Ruby
   * code runs until the write is done, so they are as long as they were measured to be */
  result = rb_usascii_str_new(NULL, total);
  patron_form_write(RSTRING_PTR(result), form_piece, &pairs, RARRAY_LEN(pairs));
  return result;
}

/*
 * URL-unescapes a String using libcurl. The result is binary, since percent-escapes can
 * encode arbitrary bytes.
 *
 * @param value [String]
 * @return [String] the unescaped string
 */
static VALUE session_unescape(VALUE self, VALUE value) {
  VALUE string = StringValue(value);
  int outlen = 0;
  char *unescaped = curl_easy_unescape(NULL, RSTRING_PTR(string), rb_long2int(RSTRING_LEN(string)), &outlen);
  VALUE result;

  if (!unescaped) rb_raise(ePatronError, "libcurl could not unescape the string");
  result = rb_str_new(unescaped, outlen);
  curl_free(unescaped);
  return result;
}

/*----------------------------------------------------------------------------*/
/* Request configuration                                                      */

static VALUE request_attr(VALUE request, ID id) {
  return rb_funcallv(request, id, 0, NULL);
}

static int header_name_is(VALUE name, const char *expected) {
  long len = (long)strlen(expected);
  long i;
  const char *p;

  if (RSTRING_LEN(name) != len) return 0;
  p = RSTRING_PTR(name);
  for (i = 0; i < len; i++) {
    if (rb_tolower((unsigned char)p[i]) != rb_tolower((unsigned char)expected[i])) return 0;
  }
  return 1;
}

static int string_contains(VALUE str, const char *needle) {
  const char *haystack = RSTRING_PTR(str);
  long len = RSTRING_LEN(str);
  long needle_len = (long)strlen(needle);
  long i;

  for (i = 0; i + needle_len <= len; i++) {
    if (memcmp(haystack + i, needle, (size_t)needle_len) == 0) return 1;
  }
  return 0;
}

static int each_http_header(VALUE key, VALUE value, VALUE self) {
  struct patron_session *s = get_session(self);
  VALUE name = rb_obj_as_string(key);
  VALUE line;

  /* "Accept-Encoding: gzip" also asks libcurl to inflate the response for us. */
  if (header_name_is(name, "Accept-Encoding") && string_contains(rb_obj_as_string(value), "gzip")) {
    setopt_or_raise(s->easy, CURLOPT_ACCEPT_ENCODING, "gzip");
  }

  /* A streamed body of unknown size goes by these, see set_request_body_from_io() */
  if (header_name_is(name, "Content-Length")) {
    VALUE length = rb_obj_as_string(value);
    char *end = NULL;
    long long parsed = strtoll(StringValueCStr(length), &end, 10);
    if (end && *end == '\0' && parsed >= 0 && RSTRING_LEN(length) > 0) s->request_content_length = (curl_off_t)parsed;
  }
  if (header_name_is(name, "Transfer-Encoding")) s->request_transfer_encoding = 1;

  line = rb_sprintf("%"PRIsVALUE": %"PRIsVALUE, name, value);
  s->headers = curl_slist_append(s->headers, StringValueCStr(line));
  return ST_CONTINUE;
}

static curl_mimepart *add_mime_part(struct patron_session *s, VALUE key) {
  curl_mimepart *part;
  VALUE name = rb_obj_as_string(key);

  if (!s->mime) s->mime = curl_mime_init(s->easy);
  part = curl_mime_addpart(s->mime);
  if (!part) rb_memerror();
  curl_mime_name(part, StringValueCStr(name));
  return part;
}

/* A multipart field is read straight out of its String, which curl_mime_data() would copy
 * instead. The String is looked up in mime_values on every read: compaction may move it while
 * the GVL is released for the poll, so a pointer into it would not stay valid. */
struct mime_value_reader {
  struct patron_session *s;
  long index;     /* into s->mime_values */
  curl_off_t pos;
};

static size_t mime_value_read_cb(char *buffer, size_t size, size_t nitems, void *userdata) {
  struct mime_value_reader *r = userdata;
  VALUE str = RARRAY_AREF(r->s->mime_values, r->index);
  curl_off_t left = (curl_off_t)RSTRING_LEN(str) - r->pos;
  size_t n = size * nitems;

  if (r->s->interrupt) return CURL_READFUNC_ABORT;
  if (left <= 0) return 0;
  if ((curl_off_t)n > left) n = (size_t)left;
  memcpy(buffer, RSTRING_PTR(str) + r->pos, n);
  r->pos += (curl_off_t)n;
  return n;
}

/* libcurl seeks back to resend the body, after a 307 or a 308 */
static int mime_value_seek_cb(void *userdata, curl_off_t offset, int origin) {
  struct mime_value_reader *r = userdata;
  curl_off_t length = (curl_off_t)RSTRING_LEN(RARRAY_AREF(r->s->mime_values, r->index));

  if (origin == SEEK_CUR) offset += r->pos;
  else if (origin == SEEK_END) offset += length;
  if (offset < 0 || offset > length) return CURL_SEEKFUNC_FAIL;
  r->pos = offset;
  return CURL_SEEKFUNC_OK;
}

static int each_mime_value(VALUE key, VALUE value, VALUE self) {
  struct patron_session *s = get_session(self);
  /* Frozen and sharing the bytes of the caller's String, so it costs no copy, and the caller
   * changing theirs during the transfer does not change what is sent */
  VALUE str = rb_str_new_frozen(rb_obj_as_string(value));
  curl_mimepart *part = add_mime_part(s, key);
  struct mime_value_reader *r;

  if (NIL_P(s->mime_values)) SESSION_WRITE(s, mime_values, rb_ary_new());
  rb_ary_push(s->mime_values, str);
  r = ALLOC(struct mime_value_reader);
  r->s = s;
  r->index = RARRAY_LEN(s->mime_values) - 1;
  r->pos = 0;
  /* libcurl owns `r` from here on, and frees it with ruby_xfree when the mime is freed */
  if (curl_mime_data_cb(part, (curl_off_t)RSTRING_LEN(str), mime_value_read_cb, mime_value_seek_cb, ruby_xfree, r) != CURLE_OK) {
    ruby_xfree(r);
    rb_raise(ePatronError, "libcurl could not take the multipart field");
  }
  return ST_CONTINUE;
}

static int each_mime_file(VALUE key, VALUE value, VALUE self) {
  struct patron_session *s = get_session(self);
  VALUE path = rb_obj_as_string(value);
  curl_mimepart *part = add_mime_part(s, key);

  FilePathValue(path);
  if (curl_mime_filedata(part, StringValueCStr(path)) != CURLE_OK) {
    rb_raise(rb_eArgError, "Unable to read file for multipart upload: %"PRIsVALUE, path);
  }
  return ST_CONTINUE;
}

static FILE *open_file(VALUE filename, const char *mode) {
  FILE *handle;

  FilePathValue(filename);
  handle = fopen(StringValueCStr(filename), mode);
  if (!handle) rb_sys_fail_str(filename);
  return handle;
}

static void set_request_body_from_file(struct patron_session *s, VALUE path) {
  struct stat st;

  s->request_body_file = open_file(path, "rb");
  if (fstat(fileno(s->request_body_file), &st) != 0) rb_sys_fail_str(path);

  setopt_or_raise(s->easy, CURLOPT_UPLOAD, 1L);
  setopt_or_raise(s->easy, CURLOPT_READFUNCTION, file_read_cb);
  setopt_or_raise(s->easy, CURLOPT_READDATA, s);
  setopt_or_raise(s->easy, CURLOPT_SEEKFUNCTION, file_seek_cb);
  setopt_or_raise(s->easy, CURLOPT_SEEKDATA, s);
  setopt_or_raise(s->easy, CURLOPT_INFILESIZE_LARGE, (curl_off_t)st.st_size);
}

/* Size comes from #size when there is one (minus #pos, for a half-read StringIO), then from
 * a Content-Length header, and failing both the body goes out chunked. libcurl would pick
 * chunked by itself too, but it would then send it alongside an app-supplied Content-Length. */
static void set_request_body_from_io(struct patron_session *s, VALUE io) {
  curl_off_t size = -1;

  SESSION_WRITE(s, upload_io, io);
  SESSION_WRITE(s, upload_buf, rb_str_buf_new(0));
  s->upload_io_origin = 0;
  s->upload_io_partial = rb_respond_to(io, id_readpartial);

  if (rb_respond_to(io, id_size)) {
    VALUE value = rb_funcallv(io, id_size, 0, NULL);
    if (!NIL_P(value)) {
      size = NUM2OFFT(value);
      if (rb_respond_to(io, id_pos)) {
        s->upload_io_origin = NUM2OFFT(rb_funcallv(io, id_pos, 0, NULL));
        size = size > s->upload_io_origin ? size - s->upload_io_origin : 0;
      }
    }
  }
  if (size < 0) size = s->request_content_length;
  if (size < 0 && !s->request_transfer_encoding) {
    s->headers = curl_slist_append(s->headers, "Transfer-Encoding: chunked");
  }

  setopt_or_raise(s->easy, CURLOPT_UPLOAD, 1L);
  setopt_or_raise(s->easy, CURLOPT_READFUNCTION, io_read_cb);
  setopt_or_raise(s->easy, CURLOPT_READDATA, s);
  setopt_or_raise(s->easy, CURLOPT_SEEKFUNCTION, io_seek_cb);
  setopt_or_raise(s->easy, CURLOPT_SEEKDATA, s);
  if (size >= 0) setopt_or_raise(s->easy, CURLOPT_INFILESIZE_LARGE, size);
}

/* #to_path wins over #read so that a File keeps going through fread(). Every IO has a
 * #to_path since Ruby 3.2, which is nil for a pipe or a socket. */
static void set_request_body(struct patron_session *s, VALUE stringable_or_file) {
  VALUE path = Qnil;

  if (rb_respond_to(stringable_or_file, id_to_path)) path = rb_funcallv(stringable_or_file, id_to_path, 0, NULL);

  if (!NIL_P(path)) {
    set_request_body_from_file(s, rb_obj_as_string(path));
  } else if (rb_respond_to(stringable_or_file, id_read)) {
    set_request_body_from_io(s, stringable_or_file);
  } else {
    VALUE data = rb_obj_as_string(stringable_or_file);
    SESSION_WRITE(s, upload_data, data);
    setopt_or_raise(s->easy, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)RSTRING_LEN(data));
    setopt_or_raise(s->easy, CURLOPT_POSTFIELDS, RSTRING_PTR(data));
  }
}

static long seconds_to_milliseconds(VALUE seconds) {
  return (long)(NUM2DBL(seconds) * 1000.0);
}

static long lookup_version(VALUE table, VALUE requested, VALUE error_class, const char *what) {
  VALUE key = rb_obj_as_string(requested);
  VALUE found = rb_hash_lookup2(table, key, Qundef);

  if (found == Qundef) rb_raise(error_class, "Unsupported %s: %"PRIsVALUE, what, key);
  return NUM2LONG(found);
}

static void set_string_option(struct patron_session *s, CURLoption option, VALUE value, int is_path) {
  VALUE str = is_path ? rb_funcallv(value, id_to_s, 0, NULL) : rb_obj_as_string(value);
  if (is_path) FilePathValue(str);
  setopt_or_raise(s->easy, option, StringValueCStr(str));
}

/* The TLS library libcurl uses, such as "OpenSSL/3.0.11" or "GnuTLS/3.7.9" */
static const char *tls_backend(void) {
  const char *version = curl_version_info(CURLVERSION_NOW)->ssl_version;
  return version ? version : "none";
}

/* An attribute given as the thing itself whose libcurl option the TLS backend does not take. `instead`
 * is the attribute that takes a path to it */
NORETURN(static void raise_not_from_memory(VALUE klass, CURLcode code, const char *name, const char *instead));
static void raise_not_from_memory(VALUE klass, CURLcode code, const char *name, const char *instead) {
  char message[256];
  snprintf(message, sizeof(message), "%s needs a libcurl whose TLS backend takes it from memory, and %s's (%s) does "
           "not - write it to a file and give the path to %s instead", name, curl_version_info(CURLVERSION_NOW)->version,
           tls_backend(), instead);
  raise_curl_error(klass, code, message);
}

/* CURL_BLOB_COPY: libcurl keeps its own copy, so the String may go away or change after this */
static void set_blob_option(struct patron_session *s, CURLoption option, VALUE value, VALUE klass,
                            const char *name, const char *instead) {
  struct curl_blob blob;
  VALUE str = rb_obj_as_string(value);
  CURLcode rc;

  blob.data = RSTRING_PTR(str);
  blob.len = (size_t)RSTRING_LEN(str);
  blob.flags = CURL_BLOB_COPY;
  rc = curl_easy_setopt(s->easy, option, &blob);
  RB_GC_GUARD(str);
  if (rc == CURLE_NOT_BUILT_IN || rc == CURLE_UNKNOWN_OPTION) raise_not_from_memory(klass, rc, name, instead);
  if (rc != CURLE_OK) raise_curl_error(klass, rc, NULL);
}

/* libcurl verifies nothing on a connection for a cert_store, and has every connection - a redirect's
 * next hop too - made anew, with a full handshake, so that its certificates are there for prereq_cb
 * to hand to the store. The connections are not kept for another request either, and cert_store
 * transfers run on a multi handle of their own: no connection libcurl did not verify, or that the
 * store did not, ever goes to a transfer of the other kind */
static void set_cert_store_options(struct patron_session *s, VALUE store, VALUE verify_hostname) {
  curl_version_info_data *info = curl_version_info(CURLVERSION_NOW);
  CURLcode rc;

  if (info->version_num < 0x075000) {
    rb_raise(ePatronError, "cert_store needs libcurl 7.80.0 or newer (for CURLOPT_PREREQFUNCTION), this is %s", info->version);
  }
  rc = curl_easy_setopt(s->easy, CURLOPT_CERTINFO, 1L);
  if (rc != CURLE_OK) {
    char message[256];
    snprintf(message, sizeof(message), "cert_store needs libcurl to report the certificates of the server "
             "(CURLOPT_CERTINFO), and %s's TLS backend (%s) does not", info->version, tls_backend());
    raise_curl_error(ePatronError, rc, message);
  }
  setopt_or_raise(s->easy, CURLOPT_SSL_VERIFYPEER, 0L);
  setopt_or_raise(s->easy, CURLOPT_SSL_VERIFYHOST, 0L);
  setopt_or_raise(s->easy, CURLOPT_FRESH_CONNECT, 1L);
  setopt_or_raise(s->easy, CURLOPT_FORBID_REUSE, 1L);
  /* A resumed TLS session need not come with the certificates */
  setopt_or_raise(s->easy, CURLOPT_SSL_SESSIONID_CACHE, 0L);
  SESSION_WRITE(s, cert_store, store);
  s->verify_hostname_off = verify_hostname == Qfalse;
}

static int is_pem_type(VALUE type) {
  VALUE name;
  if (NIL_P(type)) return 1;
  name = rb_obj_as_string(type);
  return RSTRING_LEN(name) == 3 && header_name_is(name, "PEM");
}

static void set_options_from_request(struct patron_session *s, VALUE request) {
  VALUE self = s->self;
  CURL *easy;
  VALUE action_name, headers, url, value, upload_data, file_name;
  VALUE client_cert, client_key, ca_file, ca_directory, ca_blob;
  ID action;

  easy = curl_easy_duphandle(s->base);
  if (!easy) rb_memerror();
  /* Assigned before anything can raise so that cleanup() releases it. */
  s->easy = easy;
  /* duphandle() hands back a handle "as if CURLOPT_SHARE was unset" (its man page), so the
   * share with the cookies and TLS sessions must be attached to every request handle anew. */
  curl_easy_setopt(easy, CURLOPT_SHARE, s->share);

  value = request_attr(request, id_download_byte_limit);
  s->download_byte_limit = RTEST(value) ? NUM2OFFT(value) : 0;

  value = request_attr(request, id_progress_callback);
  SESSION_WRITE(s, progress_proc, rb_obj_is_proc(value) ? value : Qnil);
  SESSION_WRITE(s, cancellation, request_attr(request, id_cancellation));

  headers = request_attr(request, id_headers);
  if (RTEST(headers)) {
    Check_Type(headers, T_HASH);
    rb_hash_foreach(headers, each_http_header, self);
  }

  if (RTEST(request_attr(request, id_force_ipv4))) {
    setopt_or_raise(easy, CURLOPT_IPRESOLVE, (long)CURL_IPRESOLVE_V4);
  }

  action_name = request_attr(request, id_action);
  action = SYM2ID(action_name);
  upload_data = request_attr(request, id_upload_data);
  file_name = request_attr(request, id_file_name);

  if (action == id_get) {
    setopt_or_raise(easy, CURLOPT_HTTPGET, 1L);
    if (RTEST(upload_data)) {
      set_request_body(s, upload_data);
      setopt_or_raise(easy, CURLOPT_CUSTOMREQUEST, "GET");
    }
    /* Downloads go through Session#get_file, which streams into the file from Ruby */
    if (RTEST(file_name)) rb_raise(rb_eArgError, "A GET with a file name has to go through Session#get_file");
  } else if (action == id_head || action == id_trace) {
    /* Neither may carry a body (RFC 9110 9.3.2 and 9.3.8), and libcurl would wait in vain for the
       response body of a HEAD that sends one, so a body is refused rather than dropped */
    if (RTEST(upload_data) || RTEST(file_name)) {
      rb_raise(rb_eArgError, "A %s request can not have a body", action == id_head ? "HEAD" : "TRACE");
    }
    if (action == id_head) {
      setopt_or_raise(easy, CURLOPT_NOBODY, 1L);
    } else {
      setopt_or_raise(easy, CURLOPT_CUSTOMREQUEST, "TRACE");
    }
  } else {
    /* Every other verb - the usual ones, OPTIONS, QUERY, PROPFIND or anything else - goes out as
       it is named, with whatever body it is given */
    VALUE verb = request_attr(request, id_action_name);
    VALUE multipart = request_attr(request, id_multipart);

    setopt_or_raise(easy, CURLOPT_CUSTOMREQUEST, StringValueCStr(verb));

    if (RTEST(multipart)) {
      if (RTEST(upload_data)) {
        Check_Type(upload_data, T_HASH);
        rb_hash_foreach(upload_data, each_mime_value, self);
      }
      if (RTEST(file_name)) {
        Check_Type(file_name, T_HASH);
        rb_hash_foreach(file_name, each_mime_file, self);
      }
      if (!s->mime) s->mime = curl_mime_init(easy);
      setopt_or_raise(easy, CURLOPT_MIMEPOST, s->mime);
    } else if (RTEST(upload_data)) {
      if (action == id_post || action == id_delete) setopt_or_raise(easy, CURLOPT_POST, 1L);
      set_request_body(s, upload_data);
    } else if (RTEST(file_name)) {
      s->headers = curl_slist_append(s->headers, "Transfer-Encoding: chunked");
      set_request_body_from_file(s, rb_obj_as_string(file_name));
    } else if (action == id_post || action == id_put || action == id_patch) {
      rb_raise(rb_eArgError, "Must provide either data or a filename when doing a PUT, POST or PATCH");
    }
  }

  setopt_or_raise(easy, CURLOPT_HTTPHEADER, s->headers);

  if (RTEST(request_attr(request, id_automatic_content_encoding))) {
    setopt_or_raise(easy, CURLOPT_ACCEPT_ENCODING, "");
  }

  url = request_attr(request, id_url);
  if (!RTEST(url)) rb_raise(rb_eArgError, "Must provide a URL");
  set_string_option(s, CURLOPT_URL, url, 0);

  value = request_attr(request, id_timeout);
  if (RTEST(value)) setopt_or_raise(easy, CURLOPT_TIMEOUT_MS, seconds_to_milliseconds(value));

  value = request_attr(request, id_connect_timeout);
  if (RTEST(value)) setopt_or_raise(easy, CURLOPT_CONNECTTIMEOUT_MS, seconds_to_milliseconds(value));

  value = request_attr(request, id_dns_cache_timeout);
  if (RTEST(value)) setopt_or_raise(easy, CURLOPT_DNS_CACHE_TIMEOUT, NUM2LONG(value));

  value = request_attr(request, id_low_speed_time);
  if (RTEST(value)) setopt_or_raise(easy, CURLOPT_LOW_SPEED_TIME, NUM2LONG(value));

  value = request_attr(request, id_low_speed_limit);
  if (RTEST(value)) setopt_or_raise(easy, CURLOPT_LOW_SPEED_LIMIT, NUM2LONG(value));

  value = request_attr(request, id_max_redirects);
  if (RTEST(value)) {
    long redirects = NUM2LONG(value);
#ifdef CURLFOLLOW_OBEYCODE
    /* Makes a 303 turn any verb into a GET (RFC 9110 15.4.4). Otherwise the verb set as
       CURLOPT_CUSTOMREQUEST goes to the new location as well, without its body */
    long follow = CURLFOLLOW_OBEYCODE;
#else
    long follow = 1L;
#endif
    setopt_or_raise(easy, CURLOPT_FOLLOWLOCATION, redirects == 0 ? 0L : follow);
    setopt_or_raise(easy, CURLOPT_MAXREDIRS, redirects);
  }

  /* Only a POST may become a GET after a 301 or a 302 (RFC 9110 15.4.2 and 15.4.3). Any other
     verb with a body - PUT, DELETE, QUERY (RFC 10008 2.5) - is sent again with it */
  if (action != id_post) setopt_or_raise(easy, CURLOPT_POSTREDIR, (long)(CURL_REDIR_POST_301 | CURL_REDIR_POST_302));

  value = request_attr(request, id_proxy);
  if (RTEST(value)) set_string_option(s, CURLOPT_PROXY, value, 0);

  value = request_attr(request, id_proxy_type);
  if (RTEST(value)) setopt_or_raise(easy, CURLOPT_PROXYTYPE, NUM2LONG(value));

  /* An empty String counts too: it stops libcurl from reading NO_PROXY from the environment */
  value = request_attr(request, id_no_proxy);
  if (!NIL_P(value)) set_string_option(s, CURLOPT_NOPROXY, value, 0);

  /* Not CURLOPT_RESOLVE: its entries end up in the DNS cache, which outlives the request, and a connection
   * that is open already gets reused whatever they say. libcurl compares this one before it reuses any */
  value = request_attr(request, id_connect_to_entries);
  if (!NIL_P(value)) {
    Check_Type(value, T_ARRAY);
    for (long i = 0; i < RARRAY_LEN(value); i++) {
      VALUE entry = rb_ary_entry(value, i);
      struct curl_slist *list = curl_slist_append(s->connect_to, StringValueCStr(entry));
      if (!list) rb_memerror();
      s->connect_to = list;
    }
    setopt_or_raise(easy, CURLOPT_CONNECT_TO, s->connect_to);
  }

  value = request_attr(request, id_credentials);
  if (RTEST(value)) {
    setopt_or_raise(easy, CURLOPT_HTTPAUTH, NUM2LONG(request_attr(request, id_auth_type)));
    set_string_option(s, CURLOPT_USERPWD, value, 0);
  }

  if (RTEST(request_attr(request, id_ignore_content_length))) {
    setopt_or_raise(easy, CURLOPT_IGNORE_CONTENT_LENGTH, 1L);
  }

  if (RTEST(request_attr(request, id_insecure))) {
    setopt_or_raise(easy, CURLOPT_SSL_VERIFYPEER, 0L);
    setopt_or_raise(easy, CURLOPT_SSL_VERIFYHOST, 0L);
  }

  /* Only an explicit false: nil is the default, which verifies the name */
  if (request_attr(request, id_verify_hostname) == Qfalse) {
    setopt_or_raise(easy, CURLOPT_SSL_VERIFYHOST, 0L);
  }

  value = request_attr(request, id_ssl_version);
  if (RTEST(value)) {
    setopt_or_raise(easy, CURLOPT_SSLVERSION, lookup_version(hSSLVersions, value, eUnsupportedSSLVersion, "SSL version"));
  }

  value = request_attr(request, id_ciphers);
  if (RTEST(value)) set_string_option(s, CURLOPT_SSL_CIPHER_LIST, value, 0);

  value = request_attr(request, id_http_version);
  if (RTEST(value)) {
    setopt_or_raise(easy, CURLOPT_HTTP_VERSION, lookup_version(hHTTPVersions, value, eUnsupportedHTTPVersion, "HTTP version"));
  }

  value = request_attr(request, id_ssl_cert);
  if (RTEST(value)) set_string_option(s, CURLOPT_SSLCERT, value, 1);

  value = request_attr(request, id_ssl_cert_type);
  if (RTEST(value)) set_string_option(s, CURLOPT_SSLCERTTYPE, value, 0);

  value = request_attr(request, id_ssl_key);
  if (RTEST(value)) set_string_option(s, CURLOPT_SSLKEY, value, 1);

  client_cert = request_attr(request, id_client_cert);
  client_key = request_attr(request, id_client_key);
  /* libcurl's GnuTLS backend takes these and then leaves them out of the handshake without a word */
  if ((RTEST(client_cert) || RTEST(client_key)) && strncmp(tls_backend(), "GnuTLS", 6) == 0) {
    raise_not_from_memory(eClientCertificateError, CURLE_NOT_BUILT_IN, RTEST(client_cert) ? "client_cert" : "client_key",
                          RTEST(client_cert) ? "ssl_cert" : "ssl_key");
  }
  if (RTEST(client_cert)) {
    set_blob_option(s, CURLOPT_SSLCERT_BLOB, client_cert, eClientCertificateError, "client_cert", "ssl_cert");
  }
  if (RTEST(client_key)) {
    set_blob_option(s, CURLOPT_SSLKEY_BLOB, client_key, eClientCertificateError, "client_key", "ssl_key");
  }

  value = request_attr(request, id_ssl_key_password);
  if (RTEST(value)) {
    set_string_option(s, CURLOPT_KEYPASSWD, value, 0);
  } else if (RTEST(client_key) || (RTEST(client_cert) && is_pem_type(request_attr(request, id_ssl_cert_type)))) {
    /* An encrypted PEM key from memory with no password crashes libcurl (its passwd_callback reads
     * the NULL password), where an empty one makes it fail to load the key, as it should */
    setopt_or_raise(easy, CURLOPT_KEYPASSWD, "");
  }

  /* The CAs given replace the ones libcurl was built with rather than adding to them. Unsetting an
   * option a backend does not support anyway fails, which is fine */
  ca_file = request_attr(request, id_cert_bundle_path);
  ca_directory = request_attr(request, id_cert_directory_path);
  ca_blob = request_attr(request, id_cert_bundle);
  if (RTEST(ca_file) || RTEST(ca_directory) || RTEST(ca_blob)) {
    if (RTEST(ca_file)) {
      set_string_option(s, CURLOPT_CAINFO, ca_file, 1);
    } else {
      curl_easy_setopt(easy, CURLOPT_CAINFO, NULL);
    }
    if (RTEST(ca_directory)) {
      set_string_option(s, CURLOPT_CAPATH, ca_directory, 1);
    } else {
      curl_easy_setopt(easy, CURLOPT_CAPATH, NULL);
    }
    if (RTEST(ca_blob)) set_blob_option(s, CURLOPT_CAINFO_BLOB, ca_blob, ePatronError, "cert_bundle", "cert_bundle_path");
  }

  value = request_attr(request, id_cert_store);
  if (RTEST(value) && !RTEST(request_attr(request, id_insecure))) {
    set_cert_store_options(s, value, request_attr(request, id_verify_hostname));
  }

  value = request_attr(request, id_buffer_size);
  if (RTEST(value)) setopt_or_raise(easy, CURLOPT_BUFFERSIZE, NUM2LONG(value));

  value = request_attr(request, id_read_timeout);
  s->read_timeout = RTEST(value) ? NUM2DBL(value) : 0.0;
}

/*----------------------------------------------------------------------------*/
/* Response                                                                   */

static void set_timing(CURL *easy, VALUE timings, const char *key, CURLINFO info) {
  curl_off_t microseconds = 0;
  if (curl_easy_getinfo(easy, info, &microseconds) == CURLE_OK) {
    rb_hash_aset(timings, ID2SYM(rb_intern(key)), rb_float_new((double)microseconds / 1000000.0));
  }
}

/* libcurl's cumulative transfer marks in seconds since the request started:
 * namelookup <= connect <= appconnect <= pretransfer <= starttransfer <= total. */
static VALUE create_timings(CURL *easy) {
  VALUE timings = rb_hash_new();
  set_timing(easy, timings, "namelookup",    CURLINFO_NAMELOOKUP_TIME_T);
  set_timing(easy, timings, "connect",       CURLINFO_CONNECT_TIME_T);
  set_timing(easy, timings, "appconnect",    CURLINFO_APPCONNECT_TIME_T);
  set_timing(easy, timings, "pretransfer",   CURLINFO_PRETRANSFER_TIME_T);
  set_timing(easy, timings, "starttransfer", CURLINFO_STARTTRANSFER_TIME_T);
  set_timing(easy, timings, "redirect",      CURLINFO_REDIRECT_TIME_T);
  set_timing(easy, timings, "total",         CURLINFO_TOTAL_TIME_T);
  return timings;
}

static VALUE create_response(struct patron_session *s) {
  VALUE self = s->self;
  CURL *easy = s->easy;
  VALUE kwargs = rb_hash_new();
  char *effective_url = NULL;
  long code = 0;
  long redirect_count = 0;
  VALUE klass;

  curl_easy_getinfo(easy, CURLINFO_EFFECTIVE_URL, &effective_url);
  curl_easy_getinfo(easy, CURLINFO_RESPONSE_CODE, &code);
  curl_easy_getinfo(easy, CURLINFO_REDIRECT_COUNT, &redirect_count);

  rb_hash_aset(kwargs, ID2SYM(id_url_kw), effective_url ? rb_usascii_str_new_cstr(effective_url) : Qnil);
  rb_hash_aset(kwargs, ID2SYM(id_status_kw), LONG2NUM(code));
  rb_hash_aset(kwargs, ID2SYM(id_redirect_count_kw), LONG2NUM(redirect_count));
  rb_hash_aset(kwargs, ID2SYM(id_header_data_kw), s->header_buf);
  rb_hash_aset(kwargs, ID2SYM(id_body_kw), s->body_buf);
  rb_hash_aset(kwargs, ID2SYM(id_default_charset_kw), rb_funcallv(self, id_default_response_charset, 0, NULL));
  rb_hash_aset(kwargs, ID2SYM(id_timings_kw), create_timings(easy));

  klass = rb_funcallv(self, id_response_class, 0, NULL);
  return rb_class_new_instance_kw(1, &kwargs, klass, RB_PASS_KEYWORDS);
}

/*----------------------------------------------------------------------------*/
/* Performing a request                                                       */

struct poll_context {
  CURLM *multi;
  int timeout_ms;
  CURLMcode rc;
};

static void *poll_without_gvl(void *ptr) {
  struct poll_context *ctx = ptr;
  ctx->rc = curl_multi_poll(ctx->multi, NULL, 0, ctx->timeout_ms, NULL);
  return NULL;
}

/* Runs without the GVL whenever Ruby needs this thread back (Thread#kill, Thread#raise,
 * signals, interpreter exit). Only wakes the poll; Ruby decides after it returns whether
 * there is an exception to raise. */
static void wakeup_poll(void *ptr) {
  struct patron_session *s = ptr;
  curl_multi_wakeup(s->multi);
}

/* Blocks the whole thread until libcurl has something to do, with the GVL released */
static void wait_without_scheduler(struct patron_session *s, long max_ms) {
  struct poll_context ctx = { s->multi, (int)max_ms, CURLM_OK };
  /* Pending Ruby interrupts are raised right here as rb_nogvl returns; the rb_ensure
   * around the request takes care of the half-finished transfer. */
  rb_nogvl(poll_without_gvl, &ctx, wakeup_poll, s, RB_NOGVL_UBF_ASYNC_SAFE);
  if (ctx.rc != CURLM_OK) rb_raise(ePatronError, "%s", curl_multi_strerror(ctx.rc));
}

static VALUE float_seconds(long milliseconds) {
  return rb_float_new((double)milliseconds / 1000.0);
}

/* An IO wrapping one of libcurl's sockets, for handing to the scheduler. FMODE_EXTERNAL keeps
 * Ruby from ever closing the descriptor; libcurl owns it. The wrappers are dropped whenever the
 * set of sockets changes and after every request, so a descriptor number the kernel reused gets
 * a fresh one. */
static VALUE socket_io(struct patron_session *s, int fd) {
  VALUE key = INT2FIX(fd);
  VALUE io = rb_hash_lookup2(s->socket_ios, key, Qnil);

  if (NIL_P(io)) {
    io = rb_io_open_descriptor(rb_cIO, fd, FMODE_READWRITE | FMODE_EXTERNAL, Qnil, Qnil, NULL);
    rb_hash_aset(s->socket_ios, key, io);
  }
  return io;
}

#define MAX_WAIT_FDS 16

/* Yields to the Fiber scheduler until libcurl has something to do, so other fibers on this thread
 * run meanwhile. Uses io_wait for the usual single socket, io_select when libcurl juggles several
 * (happy eyeballs), and a plain sleep while it has none (threaded resolver at work). */
static void wait_with_scheduler(struct patron_session *s, VALUE scheduler, long max_ms) {
  fd_set rd, wr, ex;
  int maxfd = -1, fd, nfds = 0, i;
  int fds[MAX_WAIT_FDS], events[MAX_WAIT_FDS];
  long timeout_ms = -1;
  VALUE timeout;

  FD_ZERO(&rd); FD_ZERO(&wr); FD_ZERO(&ex);
  curl_multi_fdset(s->multi, &rd, &wr, &ex, &maxfd);
  curl_multi_timeout(s->multi, &timeout_ms);
  if (timeout_ms < 0 || timeout_ms > max_ms) timeout_ms = max_ms;

  for (fd = 0; fd <= maxfd && nfds < MAX_WAIT_FDS; fd++) {
    int ev = 0;
    if (FD_ISSET(fd, &rd)) ev |= RUBY_IO_READABLE;
    if (FD_ISSET(fd, &wr)) ev |= RUBY_IO_WRITABLE;
    if (FD_ISSET(fd, &ex)) ev |= RUBY_IO_PRIORITY;
    if (!ev) continue;
    fds[nfds] = fd;
    events[nfds] = ev;
    nfds++;
  }

  if (nfds == 0) {
    /* libcurl asks to be called back within 100 ms when it has no socket to wait on */
    if (timeout_ms > 100) timeout_ms = 100;
    s->in_scheduler_wait = 1;
    rb_fiber_scheduler_kernel_sleep(scheduler, float_seconds(timeout_ms));
    s->in_scheduler_wait = 0;
    return;
  }

  if (NIL_P(s->socket_ios)) SESSION_WRITE(s, socket_ios, rb_hash_new());
  if (RHASH_SIZE(s->socket_ios) != (st_index_t)nfds) rb_hash_clear(s->socket_ios);
  for (i = 0; i < nfds; i++) {
    if (rb_hash_lookup2(s->socket_ios, INT2FIX(fds[i]), Qundef) == Qundef) {
      rb_hash_clear(s->socket_ios);
      break;
    }
  }

  timeout = float_seconds(timeout_ms);
  if (nfds == 1) {
    VALUE io = socket_io(s, fds[0]);
    s->in_scheduler_wait = 1;
    rb_fiber_scheduler_io_wait(scheduler, io, INT2NUM(events[0]), timeout);
    s->in_scheduler_wait = 0;
    return;
  }

  {
    VALUE readables = rb_ary_new(), writables = rb_ary_new(), exceptables = rb_ary_new();
    VALUE ready;

    for (i = 0; i < nfds; i++) {
      VALUE io = socket_io(s, fds[i]);
      if (events[i] & RUBY_IO_READABLE) rb_ary_push(readables, io);
      if (events[i] & RUBY_IO_WRITABLE) rb_ary_push(writables, io);
      if (events[i] & RUBY_IO_PRIORITY) rb_ary_push(exceptables, io);
    }
    s->in_scheduler_wait = 1;
    ready = rb_fiber_scheduler_io_select(scheduler, readables, writables, exceptables, timeout);
    if (ready == Qundef) {
      /* A scheduler without io_select; poll instead. Only ever happens while connecting. */
      rb_fiber_scheduler_kernel_sleep(scheduler, float_seconds(timeout_ms > 50 ? 50 : timeout_ms));
    }
    s->in_scheduler_wait = 0;
  }
}

/* Where drive_transfer() may stop before the transfer is done */
enum drive_until {
  UNTIL_DONE,
  UNTIL_HEAD,   /* the final response head is complete */
  UNTIL_DATA,   /* some bytes landed in read_buf, or it is full */
};

static void collect_done(struct patron_session *s) {
  CURLMsg *msg;
  int remaining = 0;

  while ((msg = curl_multi_info_read(s->multi, &remaining))) {
    if (msg->msg == CURLMSG_DONE && msg->easy_handle == s->easy) {
      s->done = 1;
      s->result = msg->data.result;
    }
  }
}

/* Asked with the GVL held and outside of libcurl, so whatever it raises can unwind as usual */
static int canceled(struct patron_session *s) {
  VALUE c = s->cancellation;

  if (rb_respond_to(c, id_canceled_p)) return RTEST(rb_funcallv(c, id_canceled_p, 0, NULL));
  return RTEST(rb_funcallv(c, id_call, 0, NULL));
}

static int drive_should_stop(struct patron_session *s, enum drive_until until, long read_from) {
  switch (until) {
    case UNTIL_HEAD: return s->head_complete;
    case UNTIL_DATA: return s->paused || RSTRING_LEN(s->read_buf) > read_from;
    default:         return 0;
  }
}

/* Drives the transfer until it is done or `until` holds. read_timeout is a deadline counted
 * from the last delivery, so the waits are capped at what is left of it. `read_from` is the
 * read_buf length that does not count as new data. */
static void drive_transfer(struct patron_session *s, enum drive_until until, long read_from) {
  int running = 1;
  CURLMcode mc;
  /* Set per thread; a Session inside Async { } yields to it instead of blocking the thread */
  VALUE scheduler = rb_fiber_scheduler_current();

  for (;;) {
    long wait_ms = NIL_P(s->cancellation) ? POLL_TIMEOUT_MS : CANCELLATION_POLL_MS;

    /* Before the first perform too, so a request canceled in advance never connects */
    if (!NIL_P(s->cancellation) && canceled(s)) {
      s->interrupt = INTERRUPT_CANCELED;
      break;
    }
    mc = curl_multi_perform(s->multi, &running);
    if (mc != CURLM_OK) rb_raise(ePatronError, "%s", curl_multi_strerror(mc));
    collect_done(s);
    if (s->pending_tag || s->interrupt) break;
    if (!running) s->done = 1;
    if (s->done || drive_should_stop(s, until, read_from)) break;

    if (s->read_timeout > 0 && s->connected) {
      double left = s->last_activity + s->read_timeout - monotonic_now();
      if (left <= 0) {
        s->read_timed_out = 1;
        break;
      }
      if (left * 1000.0 < (double)wait_ms) wait_ms = (long)(left * 1000.0) + 1;
    }

    if (NIL_P(scheduler)) {
      wait_without_scheduler(s, wait_ms);
    } else {
      wait_with_scheduler(s, scheduler, wait_ms);
    }
    if (s->interrupt) break;
  }
  if (s->done) mark_head_complete(s);
}

/* Raises whatever ended the transfer early, and the transfer's own failure when
 * `include_result` is set and it is done. */
static void raise_if_failed(struct patron_session *s, int include_result) {
  if (s->pending_tag) reraise_parked(s);

  if (s->interrupt == INTERRUPT_DOWNLOAD_OVERFLOW) {
    raise_curl_error(eDownloadLimitExceeded, CURLE_ABORTED_BY_CALLBACK, "Download byte limit exceeded");
  }
  if (s->interrupt == INTERRUPT_REWIND_FAILED) {
    raise_curl_error(ePatronError, CURLE_SEND_FAIL_REWIND, "The request body has to be sent again, but it cannot be rewound");
  }
  if (s->interrupt == INTERRUPT_CANCELED) {
    raise_curl_error(eAborted, CURLE_ABORTED_BY_CALLBACK, "Request canceled");
  }
  if (s->interrupt) {
    raise_curl_error(eAborted, CURLE_ABORTED_BY_CALLBACK, "Request interrupted");
  }
  if (s->read_timed_out) {
    char message[128];
    snprintf(message, sizeof(message), "Read timeout: no data received for %.3g seconds", s->read_timeout);
    raise_curl_error(eTimeoutError, CURLE_OPERATION_TIMEDOUT, message);
  }
  if (include_result && s->done && s->result != CURLE_OK) {
    raise_curl_error(error_class_for(s->result), s->result, s->error_buf);
  }
}

/* Today's request setup plus curl_multi_add_handle(). Everything it allocates is released
 * by cleanup(), which the caller must make sure runs. */
static void begin_transfer(struct patron_session *s, VALUE request, int streaming) {
  CURLMcode mc;

  s->interrupt = 0;
  s->in_scheduler_wait = 0;
  s->pending_tag = 0;
  s->error_buf[0] = '\0';
  s->streaming = streaming;
  s->paused = 0;
  s->head_complete = 0;
  s->head_length = 0;
  s->done = 0;
  s->result = CURLE_OK;
  s->read_timed_out = 0;
  s->connected = 0;
  s->last_ulnow = 0;
  s->overflow_pos = 0;
  s->read_limit = -1;
  SESSION_WRITE(s, overflow, Qnil);
  SESSION_WRITE(s, header_buf, rb_str_buf_new(HEADER_BUFFER_INITIAL_CAPACITY));
  SESSION_WRITE(s, body_buf, streaming ? Qnil : rb_str_buf_new(BODY_BUFFER_INITIAL_CAPACITY));

  s->fresh_connection = 0;
  set_options_from_request(s, request);
  if (!NIL_P(s->cert_store)) {
    if (!s->store_multi && !(s->store_multi = curl_multi_init())) rb_memerror();
    s->multi = s->store_multi;
  }
  /* A proxy's "200 Connection established" would otherwise trip the early head trigger;
   * HeaderParser keeps only the last response anyway */
  if (streaming) setopt_or_raise(s->easy, CURLOPT_SUPPRESS_CONNECT_HEADERS, 1L);
  /* The certificates are collected unverified, for the caller to verify: nothing is sent
   * over the connection, and libcurl never hands it to another transfer */
  if (s->connect_only) {
    setopt_or_raise(s->easy, CURLOPT_CONNECT_ONLY, 1L);
    setopt_or_raise(s->easy, CURLOPT_CERTINFO, 1L);
    setopt_or_raise(s->easy, CURLOPT_SSL_VERIFYPEER, 0L);
    setopt_or_raise(s->easy, CURLOPT_SSL_VERIFYHOST, 0L);
  }

  s->last_activity = monotonic_now();
  mc = curl_multi_add_handle(s->multi, s->easy);
  if (mc != CURLM_OK) rb_raise(ePatronError, "%s", curl_multi_strerror(mc));
}

struct perform_args {
  struct patron_session *s;
  VALUE request;
};

static VALUE perform(VALUE ptr) {
  struct perform_args *args = (struct perform_args *)ptr;
  struct patron_session *s = args->s;

  begin_transfer(s, args->request, 0);
  drive_transfer(s, UNTIL_DONE, 0);
  raise_if_failed(s, 1);

  /* Write the cookies accumulated in the share out to the jar, if one is configured */
  curl_easy_setopt(s->easy, CURLOPT_COOKIELIST, "FLUSH");

  return create_response(s);
}

/* Runs under rb_ensure after every request, whether it finished, raised or was interrupted. */
static VALUE cleanup(VALUE self) {
  struct patron_session *s = get_session(self);

  if (s->easy) {
    curl_multi_remove_handle(s->multi, s->easy);
    curl_easy_cleanup(s->easy);
    s->easy = NULL;
  }
  s->multi = s->default_multi;
  SESSION_WRITE(s, cert_store, Qnil);
  s->verify_hostname_off = 0;
  if (s->mime) {
    curl_mime_free(s->mime);
    s->mime = NULL;
  }
  SESSION_WRITE(s, mime_values, Qnil);
  if (s->headers) {
    curl_slist_free_all(s->headers);
    s->headers = NULL;
  }
  if (s->connect_to) {
    curl_slist_free_all(s->connect_to);
    s->connect_to = NULL;
  }
  if (s->request_body_file) {
    fclose(s->request_body_file);
    s->request_body_file = NULL;
  }

  SESSION_WRITE(s, progress_proc, Qnil);
  SESSION_WRITE(s, cancellation, Qnil);
  SESSION_WRITE(s, upload_data, Qnil);
  SESSION_WRITE(s, header_buf, Qnil);
  SESSION_WRITE(s, body_buf, Qnil);
  SESSION_WRITE(s, upload_io, Qnil);
  SESSION_WRITE(s, upload_buf, Qnil);
  SESSION_WRITE(s, read_buf, Qnil);
  SESSION_WRITE(s, overflow, Qnil);
  SESSION_WRITE(s, owner, Qnil);
  SESSION_WRITE(s, owner_thread, Qnil);
  s->in_scheduler_wait = 0;
  /* An aborted transfer closes its socket, and the next one tends to get the same number. Handed
   * the same IO again, io-event's epoll selector takes it for still registered and never wakes. */
  if (!NIL_P(s->socket_ios)) rb_hash_clear(s->socket_ios);
  s->upload_io_origin = 0;
  s->upload_io_partial = 0;
  s->request_content_length = -1;
  s->request_transfer_encoding = 0;
  s->download_byte_limit = 0;
  s->streaming = 0;
  s->paused = 0;
  s->read_timeout = 0.0;
  s->connect_only = 0;
  s->busy = 0;
  return Qnil;
}

static void raise_if_busy(struct patron_session *s) {
  if (s->busy) {
    rb_raise(ePatronError, "This Session is already performing a request in another thread or fiber; use one Session per thread or fiber");
  }
}

static void claim(struct patron_session *s) {
  s->busy = 1;
  SESSION_WRITE(s, owner, rb_fiber_current());
  SESSION_WRITE(s, owner_thread, rb_thread_current());
}

/*
 * Performs the HTTP request described by +request+ and returns a Response built with
 * #response_class. Raises a Patron::Error subclass when libcurl reports a failure.
 *
 * @param request [Patron::Request]
 * @return [Patron::Response]
 */
static VALUE session_handle_request(VALUE self, VALUE request) {
  struct patron_session *s = get_session(self);
  struct perform_args args = { s, request };

  raise_if_busy(s);
  ensure_handles_for_this_process(s);
  claim(s);
  return rb_ensure(perform, (VALUE)&args, cleanup, self);
}

static VALUE perform_handshake(VALUE ptr) {
  struct perform_args *args = (struct perform_args *)ptr;
  struct patron_session *s = args->s;

  s->connect_only = 1;
  begin_transfer(s, args->request, 0);
  drive_transfer(s, UNTIL_DONE, 0);
  raise_if_failed(s, 1);
  return certificates_from_certinfo(s);
}

/*
 * Connects to the server +request+ names, goes through the TLS handshake and returns the
 * certificates the server presented, without verifying them and without sending a request.
 *
 * @param request [Patron::Request]
 * @return [Array<String>] PEM certificates, the server's own first
 */
static VALUE session_handle_peer_certificates(VALUE self, VALUE request) {
  struct patron_session *s = get_session(self);
  struct perform_args args = { s, request };

  raise_if_busy(s);
  ensure_handles_for_this_process(s);
  claim(s);
  return rb_ensure(perform_handshake, (VALUE)&args, cleanup, self);
}

/*----------------------------------------------------------------------------*/
/* Streaming primitives. Session#stream calls them in order inside one begin/ensure:
 * transfer_start, any number of transfer_read, transfer_finish. */

static VALUE start_stream(VALUE ptr) {
  struct perform_args *args = (struct perform_args *)ptr;
  struct patron_session *s = args->s;
  CURL *easy;
  char *effective_url = NULL;
  long code = 0, redirect_count = 0;

  begin_transfer(s, args->request, 1);
  drive_transfer(s, UNTIL_HEAD, 0);
  raise_if_failed(s, 1);

  easy = s->easy;
  curl_easy_getinfo(easy, CURLINFO_EFFECTIVE_URL, &effective_url);
  curl_easy_getinfo(easy, CURLINFO_RESPONSE_CODE, &code);
  curl_easy_getinfo(easy, CURLINFO_REDIRECT_COUNT, &redirect_count);
  return rb_ary_new_from_args(4,
    LONG2NUM(code),
    effective_url ? rb_usascii_str_new_cstr(effective_url) : Qnil,
    LONG2NUM(redirect_count),
    rb_str_subseq(s->header_buf, 0, s->head_length));
}

/*
 * Starts a streamed transfer and drives it until the head of the final response is complete.
 * Raises the usual Patron::Error when the transfer fails before that, having cleaned up.
 *
 * @api private
 * @param request [Patron::Request]
 * @return [Array] status, effective URL, redirect count and the raw header data
 */
static VALUE session_transfer_start(VALUE self, VALUE request) {
  struct patron_session *s = get_session(self);
  struct perform_args args = { s, request };
  int state = 0;
  VALUE head;

  raise_if_busy(s);
  ensure_handles_for_this_process(s);
  claim(s);
  head = rb_protect(start_stream, (VALUE)&args, &state);
  if (state) {
    cleanup(self);
    rb_jump_tag(state);
  }
  return head;
}

static struct patron_session *open_stream(VALUE self) {
  struct patron_session *s = get_session(self);

  if (!s->easy || !s->streaming) rb_raise(ePatronError, "No streamed transfer is open on this Session");
  if (s->owner != rb_fiber_current()) rb_raise(ePatronError, "The streamed transfer belongs to another thread or fiber");
  return s;
}

struct read_args {
  struct patron_session *s;
  long maxlen;  /* -1 for whatever the next deliveries bring */
  long keep;    /* bytes at the start of buf to leave alone */
  VALUE buf;
};

/* Moves what is waiting in the overflow buffer into the caller's String, as much as fits */
static void drain_overflow(struct patron_session *s, struct read_args *a) {
  long waiting, n;

  if (NIL_P(s->overflow)) return;
  waiting = RSTRING_LEN(s->overflow) - s->overflow_pos;
  if (waiting <= 0) return;

  n = a->maxlen < 0 ? waiting : (waiting < a->maxlen ? waiting : a->maxlen);
  rb_str_cat(a->buf, RSTRING_PTR(s->overflow) + s->overflow_pos, n);
  s->overflow_pos += n;
  if (s->overflow_pos == RSTRING_LEN(s->overflow)) {
    rb_str_set_len(s->overflow, 0);
    s->overflow_pos = 0;
  }
}

static VALUE read_into_buf(VALUE ptr) {
  struct read_args *a = (struct read_args *)ptr;
  struct patron_session *s = a->s;
  long placed;

  drain_overflow(s, a);

  if (RSTRING_LEN(a->buf) == a->keep && s->paused) {
    CURLcode rc;
    s->paused = 0;
    s->last_activity = monotonic_now();
    /* This may deliver the paused bytes right here, before any curl_multi_perform() */
    rc = curl_easy_pause(s->easy, CURLPAUSE_CONT);
    if (rc != CURLE_OK) raise_curl_error(error_class_for(rc), rc, s->error_buf);
  }

  if (RSTRING_LEN(a->buf) == a->keep && !s->done) {
    s->last_activity = monotonic_now();
    drive_transfer(s, UNTIL_DATA, a->keep);
  }

  placed = RSTRING_LEN(a->buf) - a->keep;
  raise_if_failed(s, placed == 0);
  if (placed == 0 && s->done) return Qnil;
  return LONG2NUM(placed);
}

static VALUE read_done(VALUE ptr) {
  struct read_args *a = (struct read_args *)ptr;
  SESSION_WRITE(a->s, read_buf, Qnil);
  /* An exception out of the scheduler wait leaves it set, and the stream's own
   * ensure blocks run before transfer_finish gets to cleanup() */
  a->s->in_scheduler_wait = 0;
  return Qnil;
}

/*
 * Receives the next bytes of the streamed body into +buf+, which libcurl writes into directly.
 * The String is only ever written to during this call.
 *
 * @api private
 * @overload transfer_read(maxlen, buf, keep = 0)
 *   @param maxlen [Integer, nil] most bytes to place, nil for whatever the next deliveries bring
 *   @param buf [String] truncated to +keep+ bytes and appended to, made binary
 *   @param keep [Integer] bytes at the start of +buf+ to leave in place
 * @return [Integer, nil] the bytes placed, nil at the end of the body
 */
static VALUE session_transfer_read(int argc, VALUE *argv, VALUE self) {
  struct patron_session *s = open_stream(self);
  VALUE maxlen, buf, keep;
  struct read_args args;

  rb_scan_args(argc, argv, "21", &maxlen, &buf, &keep);
  StringValue(buf);
  args.s = s;
  args.buf = buf;
  args.maxlen = NIL_P(maxlen) ? -1 : NUM2LONG(maxlen);
  args.keep = NIL_P(keep) ? 0 : NUM2LONG(keep);
  if (args.maxlen < -1) rb_raise(rb_eArgError, "negative length %ld given", args.maxlen);
  if (args.keep < 0 || args.keep > RSTRING_LEN(buf)) rb_raise(rb_eArgError, "keep out of range");

  /* A frozen or shared String raises or gets its own copy here, rather than being scribbled on */
  rb_str_modify(buf);
  rb_str_set_len(buf, args.keep);
  if (ENCODING_GET(buf) != rb_ascii8bit_encindex()) rb_enc_associate_index(buf, rb_ascii8bit_encindex());
  if (args.maxlen == 0) return INT2FIX(0);
  if (args.maxlen > 0) rb_str_modify_expand(buf, args.maxlen);

  s->read_limit = args.maxlen < 0 ? -1 : args.keep + args.maxlen;
  SESSION_WRITE(s, read_buf, buf);
  return rb_ensure(read_into_buf, (VALUE)&args, read_done, (VALUE)&args);
}

static VALUE finish_stream(VALUE ptr) {
  struct patron_session *s = (struct patron_session *)ptr;
  curl_off_t downloaded = 0, uploaded = 0;
  int complete = s->done && s->result == CURLE_OK && !s->interrupt && !s->pending_tag;
  VALUE trailer_data;

  curl_easy_getinfo(s->easy, CURLINFO_SIZE_DOWNLOAD_T, &downloaded);
  curl_easy_getinfo(s->easy, CURLINFO_SIZE_UPLOAD_T, &uploaded);
  if (complete && RSTRING_LEN(s->header_buf) > s->head_length) {
    trailer_data = rb_str_subseq(s->header_buf, s->head_length, RSTRING_LEN(s->header_buf) - s->head_length);
  } else {
    trailer_data = rb_str_new(NULL, 0);
  }
  curl_easy_setopt(s->easy, CURLOPT_COOKIELIST, "FLUSH");

  return rb_ary_new_from_args(5, LL2NUM(downloaded), LL2NUM(uploaded), create_timings(s->easy),
                              complete ? Qtrue : Qfalse, trailer_data);
}

/*
 * Ends the streamed transfer, whether or not its body was received in full. A no-op when
 * this thread or fiber has no streamed transfer open.
 *
 * @api private
 * @return [Array, nil] downloaded bytes, uploaded bytes, timings, whether the transfer completed,
 *   and the raw trailer lines
 */
static VALUE session_transfer_finish(VALUE self) {
  struct patron_session *s = get_session(self);

  if (!s->easy || !s->streaming || s->owner != rb_fiber_current()) return Qnil;
  return rb_ensure(finish_stream, (VALUE)s, cleanup, self);
}

struct scheduler_raise_args {
  VALUE scheduler;
  VALUE fiber;
  VALUE exc;
};

static VALUE scheduler_raise(VALUE ptr) {
  struct scheduler_raise_args *a = (struct scheduler_raise_args *)ptr;
  return rb_funcall(a->scheduler, id_raise, 2, a->fiber, a->exc);
}

/* curl_multi_wakeup() does not reach an owner parked in the Fiber scheduler: libcurl's wakeup
 * socket is not among the ones curl_multi_fdset() hands out. So raise into the owner instead,
 * through the scheduler's #raise, which is what Async::Task#stop uses. That queues the calling
 * fiber to be resumed; a bare Fiber#raise would transfer away from it for good. Without such a
 * scheduler the owner notices the flag at its next wait cap. */
static void raise_into_waiting_owner(struct patron_session *s) {
  struct scheduler_raise_args args;
  int state = 0;

  if (!s->in_scheduler_wait) return;
  if (s->owner_thread != rb_thread_current() || s->owner == rb_fiber_current()) return;
  if (!RTEST(rb_fiber_alive_p(s->owner))) return;
  args.scheduler = rb_fiber_scheduler_current();
  if (NIL_P(args.scheduler) || !rb_respond_to(args.scheduler, id_raise)) return;

  args.fiber = s->owner;
  args.exc = build_curl_error(eAborted, CURLE_ABORTED_BY_CALLBACK, "Request interrupted");
  s->in_scheduler_wait = 0;
  rb_protect(scheduler_raise, (VALUE)&args, &state);
  if (state) {
    /* Could not raise into the owner, so the flag stops it at its next wait cap. Anything
     * else, such as this fiber being stopped while it waited to be resumed, is not ours. */
    if (!rb_obj_is_kind_of(rb_errinfo(), eFiberError)) rb_jump_tag(state);
    rb_set_errinfo(Qnil);
  }
}

/*
 * Aborts the request currently in flight on this Session, which then raises Patron::Aborted.
 * Safe to call from another thread. Called from another fiber on the thread of the request,
 * under a Fiber scheduler with a #raise of its own (Async), it raises the Aborted into the
 * waiting fiber at once, the way Async::Task#stop does.
 *
 * @return self
 */
/* Whether a request is in flight on this Session, in any thread or fiber */
static VALUE session_busy_p(VALUE self) {
  return get_session(self)->busy ? Qtrue : Qfalse;
}

static VALUE session_interrupt(VALUE self) {
  struct patron_session *s = get_session(self);

  s->interrupt = INTERRUPT_ABORT;
  if (s->multi) curl_multi_wakeup(s->multi);
  raise_into_waiting_owner(s);
  return self;
}

/*
 * Enables cookie handling: in memory when +path+ is empty, otherwise read from and written
 * back to the file at +path+.
 */
static VALUE session_set_cookie_file(VALUE self, VALUE path) {
  struct patron_session *s = get_session(self);
  const char *file_path = StringValueCStr(path);

  if (*file_path) setopt_or_raise(s->base, CURLOPT_COOKIEJAR, file_path);
  setopt_or_raise(s->base, CURLOPT_COOKIEFILE, file_path);
  return self;
}

/*
 * Sends libcurl's verbose output to +io+, or disables it when +io+ is nil.
 */
static VALUE session_set_debug_io(VALUE self, VALUE io) {
  struct patron_session *s = get_session(self);

  SESSION_WRITE(s, debug_io, io);
  setopt_or_raise(s->base, CURLOPT_VERBOSE, NIL_P(io) ? 0L : 1L);
  return self;
}

/*----------------------------------------------------------------------------*/
/* Init                                                                       */

static VALUE shareable_table(void) {
  return rb_hash_new();
}

static void table_entry(VALUE table, const char *name, long value) {
  rb_hash_aset(table, rb_interned_str_cstr(name), LONG2NUM(value));
}

void Init_session_ext(void) {
  /* Must precede the method definitions it applies to. There is no mutable global state:
   * every handle belongs to one Session, and libcurl's own globals are initialised once here. */
  rb_ext_ractor_safe(true);

  curl_global_init(CURL_GLOBAL_ALL);
  rb_require("patron/error");
  rb_require("patron/request");

#define DEFINE_ID(name) id_##name = rb_intern_const(#name);
  REQUEST_ATTRIBUTES(DEFINE_ID)
#undef DEFINE_ID
  id_to_path = rb_intern_const("to_path");
  id_to_s = rb_intern_const("to_s");
  id_read = rb_intern_const("read");
  id_readpartial = rb_intern_const("readpartial");
  id_size = rb_intern_const("size");
  id_pos = rb_intern_const("pos");
  id_seek = rb_intern_const("seek");
  id_rewind = rb_intern_const("rewind");
  id_response_class = rb_intern_const("response_class");
  id_default_response_charset = rb_intern_const("default_response_charset");
  id_get = rb_intern_const("get");
  id_post = rb_intern_const("post");
  id_put = rb_intern_const("put");
  id_patch = rb_intern_const("patch");
  id_delete = rb_intern_const("delete");
  id_head = rb_intern_const("head");
  id_trace = rb_intern_const("trace");
  id_ivar_curl_code = rb_intern_const("@curl_code");
  id_raise = rb_intern_const("raise");
  id_canceled_p = rb_intern_const("canceled?");
  id_call = rb_intern_const("call");
  id_verify_connection = rb_intern_const("verify_connection");
  id_url_kw = rb_intern_const("url");
  id_status_kw = rb_intern_const("status");
  id_redirect_count_kw = rb_intern_const("redirect_count");
  id_header_data_kw = rb_intern_const("header_data");
  id_body_kw = rb_intern_const("body");
  id_default_charset_kw = rb_intern_const("default_charset");
  id_timings_kw = rb_intern_const("timings");

  mPatron = rb_define_module("Patron");

  /* These are Ruby-defined classes and tables, not immortal rb_define_class() ones,
   * so the GC has to know about the slots or compaction leaves them dangling */
  rb_global_variable(&cRequest);
  rb_global_variable(&hSSLVersions);
  rb_global_variable(&hHTTPVersions);
  rb_global_variable(&ePatronError);
  rb_global_variable(&eUnsupportedProtocol);
  rb_global_variable(&eUnsupportedSSLVersion);
  rb_global_variable(&eUnsupportedHTTPVersion);
  rb_global_variable(&eURLFormatError);
  rb_global_variable(&eHostResolutionError);
  rb_global_variable(&eConnectionFailed);
  rb_global_variable(&ePartialFileError);
  rb_global_variable(&eTimeoutError);
  rb_global_variable(&eTooManyRedirects);
  rb_global_variable(&eAborted);
  rb_global_variable(&eDownloadLimitExceeded);
  rb_global_variable(&eClientCertificateError);
  rb_global_variable(&eCertificateVerificationError);
  rb_global_variable(&mTLSChecks);
  rb_global_variable(&eFiberError);

  ePatronError = rb_const_get(mPatron, rb_intern("Error"));
  eUnsupportedProtocol = rb_const_get(mPatron, rb_intern("UnsupportedProtocol"));
  eUnsupportedSSLVersion = rb_const_get(mPatron, rb_intern("UnsupportedSSLVersion"));
  eUnsupportedHTTPVersion = rb_const_get(mPatron, rb_intern("UnsupportedHTTPVersion"));
  eURLFormatError = rb_const_get(mPatron, rb_intern("URLFormatError"));
  eHostResolutionError = rb_const_get(mPatron, rb_intern("HostResolutionError"));
  eConnectionFailed = rb_const_get(mPatron, rb_intern("ConnectionFailed"));
  ePartialFileError = rb_const_get(mPatron, rb_intern("PartialFileError"));
  eTimeoutError = rb_const_get(mPatron, rb_intern("TimeoutError"));
  eTooManyRedirects = rb_const_get(mPatron, rb_intern("TooManyRedirects"));
  eAborted = rb_const_get(mPatron, rb_intern("Aborted"));
  eFiberError = rb_const_get(rb_cObject, rb_intern("FiberError"));
  eDownloadLimitExceeded = rb_const_get(mPatron, rb_intern("DownloadLimitExceeded"));
  eClientCertificateError = rb_const_get(mPatron, rb_intern("ClientCertificateError"));
  eCertificateVerificationError = rb_const_get(mPatron, rb_intern("CertificateVerificationError"));
  mTLSChecks = rb_const_get(mPatron, rb_intern("TLSChecks"));

  rb_define_module_function(mPatron, "libcurl_version", libcurl_version, 0);
  rb_define_module_function(mPatron, "libcurl_version_exact", libcurl_version_exact, 0);
  rb_define_module_function(mPatron, "libcurl_features", libcurl_features, 0);

  cSession = rb_define_class_under(mPatron, "Session", rb_cObject);
  /* Defined in Ruby; we only hang constants off it */
  cRequest = rb_path2class("Patron::Request");
  rb_define_alloc_func(cSession, session_alloc);

  /* escape/unescape are available on the class as well, for Patron::Util */
  rb_define_singleton_method(cSession, "escape", session_escape, 1);
  rb_define_method(cSession, "escape", session_escape, 1);
  rb_define_singleton_method(cSession, "unescape", session_unescape, 1);
  rb_define_method(cSession, "unescape", session_unescape, 1);
  rb_define_alias(cSession, "urlencode", "escape");
  rb_define_alias(cSession, "urldecode", "unescape");

  rb_define_singleton_method(rb_define_module_under(mPatron, "Util"), "encode_form_pairs", util_encode_form_pairs, 1);

  rb_define_private_method(cSession, "handle_request", session_handle_request, 1);
  rb_define_private_method(cSession, "transfer_start", session_transfer_start, 1);
  rb_define_private_method(cSession, "handle_peer_certificates", session_handle_peer_certificates, 1);
  rb_define_private_method(cSession, "transfer_read", session_transfer_read, -1);
  rb_define_private_method(cSession, "transfer_finish", session_transfer_finish, 0);
  rb_define_private_method(cSession, "set_cookie_file", session_set_cookie_file, 1);
  rb_define_private_method(cSession, "set_debug_io", session_set_debug_io, 1);
  rb_define_method(cSession, "interrupt", session_interrupt, 0);
  rb_define_private_method(cSession, "busy?", session_busy_p, 0);

  rb_define_const(cRequest, "AuthBasic", LONG2NUM(CURLAUTH_BASIC));
  rb_define_const(cRequest, "AuthDigest", LONG2NUM(CURLAUTH_DIGEST));
  rb_define_const(cRequest, "AuthAny", LONG2NUM(CURLAUTH_ANY));

  hSSLVersions = shareable_table();
  table_entry(hSSLVersions, "TLSv1", CURL_SSLVERSION_TLSv1);
  table_entry(hSSLVersions, "TLSv1_0", CURL_SSLVERSION_TLSv1_0);
  table_entry(hSSLVersions, "TLSv1_1", CURL_SSLVERSION_TLSv1_1);
  table_entry(hSSLVersions, "TLSv1_2", CURL_SSLVERSION_TLSv1_2);
  table_entry(hSSLVersions, "TLSv1_3", CURL_SSLVERSION_TLSv1_3);
  rb_define_const(cRequest, "SSL_VERSIONS", rb_ractor_make_shareable(hSSLVersions));

  hHTTPVersions = shareable_table();
  table_entry(hHTTPVersions, "None", CURL_HTTP_VERSION_NONE);
  table_entry(hHTTPVersions, "HTTPv1_0", CURL_HTTP_VERSION_1_0);
  table_entry(hHTTPVersions, "HTTPv1_1", CURL_HTTP_VERSION_1_1);
  table_entry(hHTTPVersions, "HTTPv2_0", CURL_HTTP_VERSION_2_0);
  table_entry(hHTTPVersions, "HTTPv2_TLS", CURL_HTTP_VERSION_2TLS);
  table_entry(hHTTPVersions, "HTTPv2_PRIOR", CURL_HTTP_VERSION_2_PRIOR_KNOWLEDGE);
  table_entry(hHTTPVersions, "HTTPv3", CURL_HTTP_VERSION_3);
#if LIBCURL_VERSION_NUM >= 0x075800
  table_entry(hHTTPVersions, "HTTPv3_ONLY", CURL_HTTP_VERSION_3ONLY);
#endif
  rb_define_const(cRequest, "HTTP_VERSIONS", rb_ractor_make_shareable(hHTTPVersions));

  mProxyType = rb_define_module_under(mPatron, "ProxyType");
  rb_define_const(mProxyType, "HTTP", LONG2NUM(CURLPROXY_HTTP));
  rb_define_const(mProxyType, "HTTP_1_0", LONG2NUM(CURLPROXY_HTTP_1_0));
  rb_define_const(mProxyType, "HTTPS", LONG2NUM(CURLPROXY_HTTPS));
  rb_define_const(mProxyType, "SOCKS4", LONG2NUM(CURLPROXY_SOCKS4));
  rb_define_const(mProxyType, "SOCKS5", LONG2NUM(CURLPROXY_SOCKS5));
  rb_define_const(mProxyType, "SOCKS4A", LONG2NUM(CURLPROXY_SOCKS4A));
  rb_define_const(mProxyType, "SOCKS5_HOSTNAME", LONG2NUM(CURLPROXY_SOCKS5_HOSTNAME));
}

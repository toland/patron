### Unreleased

* `Session#connect_to=` (and the `connect_to:` request option) gives the IP address to connect to for a host and port, in
  place of a DNS lookup. The `Host` header, SNI and the certificate check keep using the name from the URL. With it, an
  address that was checked before the request is the one that gets connected to, and DNS rebinding has nothing to work with

### 1.4.0

* `cancellation:` cancels one request, where `Session#interrupt` cancels whatever the Session is doing
  at the time. Give `#request`, `#stream`, `#get_stream` or `#build_request` an object with `canceled?`
  (as `Concurrent::Cancellation` from concurrent-ruby-edge has) or a callable. A request canceled in
  advance aborts without connecting, and one canceled from another thread, fiber or Ractor raises
  `Patron::Aborted` within about 16 ms, during connect and the TLS handshake as well. A late cancel
  never reaches the next request, and none is lost the way an `#interrupt` that lands just before a
  request starts is
* `Session#cancellation=` sets one for every request of the Session, the verb helpers included, the
  way `#timeout=` does. A request takes it when it is built, and a `cancellation:` of its own, `nil`
  included, replaces it. Changing it while a request is in flight raises `Patron::Error`, since that
  request would go on with the old one; assigning the one already set is always fine
* A Hash body and a Hash `:query` are encoded the same way now, whichever method takes them, and nest
  the way Rack does: `{ ids: [1, 2] }` is `ids%5B%5D=1&ids%5B%5D=2`, and a Hash inside a `#post` body is
  `a%5Bb%5D=1`. Before, an Array went out as its `inspect`, and so did a nested Hash given to `#post` or
  `#post_stream`, while the keys of a `:query` or a `data:` Hash were not escaped. A `nil` value is still
  sent as `k=`. `Util.build_query_pairs_from_hash` and `Util.build_query_string_from_hash` are deprecated
  in favour of `Util.form_encode`. Rack's own tests for `build_nested_query` run against it, and it is
  fuzzed, in C under ASan and UBSan and with random forms checked against Rack and libcurl
* Fix: nested keys in encodings that do not mix (a UTF-8 key holding a binary or a Shift_JIS one)
  raised an `Encoding::CompatibilityError`. A Hash or an Array that contains itself raises an
  `ArgumentError` now, where it recursed until the stack ran out
* Fix: a form value that escapes to 24MB or more - 8MB of binary, or 24MB of plain text - raised
  "libcurl could not escape the string", since that is where `curl_easy_escape` stops. Patron does the
  escaping itself now, into a String sized up front, which is about 7 times faster on a large value and
  needs a third of the memory
* The fields of a multipart body are read by libcurl from their Strings as it sends them, instead of
  being copied into libcurl first. A 50MB field no longer costs another 50MB for the duration of the
  request
* Fix: the values of a Hash given as `:query` were not escaped. `{ q: "a&b" }` was sent as `q=a&b`, and a
  `+` was read as a space. Values that were escaped by hand to avoid this are escaped twice now
* Type signatures for Steep and Sorbet, generated from the YARD comments in `lib/`. The gem ships `sig/`
  (RBS) and `rbi/` (RBI, which Tapioca merges in). See "Type checking" in the README
* Fix: a response whose Content-Type named the charset "internal" raised a TypeError from `decoded_body`
  and `body_decodable?`, since `Encoding.find("internal")` is nil while `Encoding.default_internal` is
  unset. It is an invalid charset now, like any other name Ruby does not know

### 1.3.0

* `Session#ciphers` (also a Request attribute and a request option) chooses the TLS cipher suites to
  allow, as a String in the format of libcurl's TLS backend or an Array joined with colons, like
  `OpenSSL::SSL::SSLContext#ciphers=`. With OpenSSL it covers TLS 1.2 and older (`CURLOPT_SSL_CIPHER_LIST`)

### 1.2.0

* Fix: a request header and a Session header whose names differ only in case were both sent (a Session
  `User-Agent` and a request `user-agent` went out as two). The request one replaces the Session one now
* Fix: a CR, LF or NUL in a header name or value was sent as it was, so a value could carry a header of
  its own. It raises an ArgumentError now
* `Session#no_proxy` (and the `no_proxy` request option) lists the hosts to reach without the proxy, and
  an empty String has libcurl ignore `NO_PROXY` in the environment, which it otherwise reads even for a
  proxy set explicitly
* Fix: reading a streamed body in pieces smaller than libcurl delivers failed with "Socket not ready for
  send/recv" or "Failed writing received data" on newer libcurl (seen on 8.16). Patron took such a
  delivery in part and paused, and libcurl does not survive a pause while it hands over held-back bytes.
  What does not fit in the String given to `read` is now kept for the next read instead
* Fix: a body given with OPTIONS, QUERY, PROPFIND or any other verb without a method of its own was dropped,
  and the request went out without it. Every verb sends its body now, except HEAD and TRACE, which raise an
  ArgumentError when given one (a HEAD body used to be dropped as well). Closes #180
* Fix: a Hash body is form-encoded with its values escaped for every verb, not only for POST. A PUT of
  `{ q: "a&b" }` used to send `q=a&b`
* Fix: following a 301, 302 or 303 sent the same verb again without its body, POST included. Every verb
  but POST now keeps its body after a 301 or a 302 (RFC 9110, and RFC 10008 for QUERY). With libcurl 8.13
  and later a 303 turns any verb into a GET, and so does a 301 or a 302 for a POST
* `Session#cacert` is `cert_bundle_path` now, the path to a PEM bundle of CA certificates. `cacert` still
  works - as a Session or Request attribute, a `Session.new` keyword and a request option - and warns once
* The CA and client certificate attributes check what they are given as it is assigned, and raise on the
  spot when it is plainly meant for another one: `cert_bundle` takes only PEM text (a path, DER or a
  non-String raise, saying what to use instead), `cert_bundle_path` and `cert_directory_path` refuse PEM
  text and anything but a String or a Pathname, and `client_cert` and `client_key` refuse a path to an
  existing file and anything else but a String
* Fix: `cert_bundle_path` (formerly `cacert`), and the new `cert_directory_path` and `cert_bundle`, replace
  the CA bundle and directory libcurl was built with instead of adding to them. Before, on a distribution
  whose libcurl has a default CA directory (`/etc/ssl/certs` on Debian and Ubuntu), `cacert` pointing at
  a private CA still let every public CA through as well. The libcurl macOS ships falls back to the
  system's trust settings whatever it is given, so there these can still only add trust
* `Session#verify_hostname = false` accepts a server certificate issued for another host name while
  still verifying its CA (libcurl's `CURLOPT_SSL_VERIFYHOST`)
* `Session#cert_directory_path`, a directory of CA certificates (`CURLOPT_CAPATH`)
* `Session#cert_bundle`, the CA certificates themselves rather than a file of them (`CURLOPT_CAINFO_BLOB`)
* `Session#cert_store`, an `OpenSSL::X509::Store` to verify servers with, for when there are no CA files
  to give (also a Request attribute and a request option). libcurl verifies nothing itself for such a
  request: once each connection is up, and before the request goes out on it, the store verifies the
  certificates the server presented and the host name is checked, for every connection - each hop of a
  redirect too. A store that refuses raises `Patron::CertificateVerificationError`, with nothing sent.
  These requests never reuse a connection or resume a TLS session, so each one makes a full handshake,
  and a client certificate is presented in that handshake before the store has seen the server.
  `cert_store` and `cert_bundle_path`/`cert_directory_path`/`cert_bundle` are the two ways to name the
  CAs to trust, and assigning one clears the other; given to a request as `nil`, any of them counts as
  not given
* `Session#peer_certificates(url)` returns the certificates a server presents in the TLS handshake,
  unverified, without sending a request (`CURLOPT_CONNECT_ONLY` with `CURLOPT_CERTINFO`)
* `Session#client_cert` and `#client_key` take the client certificate and key themselves instead of
  paths to them (`CURLOPT_SSLCERT_BLOB`, `CURLOPT_SSLKEY_BLOB`). libcurl's GnuTLS backend would leave
  them out of the handshake without a word, so with it they raise `Patron::ClientCertificateError`, as
  `cert_bundle`, which it does not take either, raises `Patron::Error`
* `read_timeout` bounds the wait for the server only. Its clock starts once the connection (and TLS
  handshake) is up and stops while libcurl connects to a redirect's next hop, so connecting is bounded
  by `connect_timeout` alone, and a request body being sent counts as activity: a slow upload used to
  raise `Patron::TimeoutError` once it outlasted the timeout
* `Request#inspect` and `Session#inspect` redact the password, the key password, the client key, the
  `Authorization`, `Proxy-Authorization` and `Cookie` headers, and the password in `url`, `base_url` and
  `proxy`
* The positional-argument forms deprecated in 1.0 say they go away in a future release, not in 1.1
* `Response#headers`, and the headers and trailers of `ResponseStream` and `TransferStats`, are a
  `Patron::Headers` - a Hash whose lookups ignore the case of the header name, since HTTP/2, HTTP/3 and
  Puma 8 send header names lowercase where most other servers capitalize them. The keys stay as they were
  received, since a signature that covers header names signs the casing it was given. Only one header per
  name is kept whatever the casing it is written under, and a header received more than once collects into
  an Array even if the casing differed between the repeats. Everything that builds a new collection
  (`merge`, `select`, `slice`, `transform_values`, ...) gives back another `Patron::Headers`; `to_h` is
  the way out to a plain Hash. `compare_by_identity` raises `TypeError`
* `Response#sized?`, also on `ResponseStream` and `TransferStats`, tells whether the response announced
  the length of its body - which is what makes `content_length` an Integer instead of nil

### 1.1.0

* `Session#stream(action, url, headers, **options) { |stream| }` and the `get_stream`, `put_stream`,
  `post_stream` (a Hash is form-encoded like `post`) and `patch_stream` helpers yield the response as soon
  as its head has arrived, and return a `Patron::TransferStats` once the block is done. The body is received
  by reading from the stream, which drives the transfer in the calling thread or fiber, so a Fiber
  scheduler, `Session#interrupt`, `Timeout` and `Thread#raise` all work mid-body
* `Patron::ResponseStream` has the head (`status`, `headers`, `content_length`, `content_type`, ...) and the
  IO-like readers `read`, `readpartial`, `each`, `each_line`, `drain!`, `eof?` and `close`. `read` and
  `readpartial` fill a String you pass in place, so `IO.copy_stream(stream, destination)` does not allocate
  per chunk. Leaving the block early closes the connection; `drain!` keeps it
* `Patron::TransferStats`, the receipt: the same head readers plus `downloaded_bytes`, `uploaded_bytes`,
  `timings`, `trailers` and `complete?`. Frozen and Ractor-shareable
* `Session#read_timeout` / `read_timeout:` bounds the wait for the next piece of a response, for streamed and
  buffered requests alike, raising `Patron::TimeoutError`. Unlike `timeout` it does not bound the whole transfer
* `Response` gains `content_length` and `content_type` (the media type without parameters)
* `get_file` (and `request(:get, ..., file: path)`) is built on `stream` and `IO.copy_stream`, and returns the
  same `Response` with a nil body as before. A `Request` with a `file_name` handed to `handle_request` as a GET
  raises `ArgumentError` now
* `Patron::SSEClient`, a server-sent events client built on `stream`: WHATWG event stream parsing, reconnects
  after the server's `retry:` interval with `Last-Event-ID`, an idle timeout, `close` from another thread or
  fiber, `UnexpectedResponse` for anything that is not an event stream and `InvalidEncoding` for an event that
  is not UTF-8. `Patron::SSEClient.parse(readable) { |event| }` runs the parser over any stream, such as the
  body of a POST inside a `post_stream` block. Closes #158
* Under a Fiber scheduler, `Session#interrupt` and `SSEClient#close` called from another fiber on the same
  thread take effect at once: `Patron::Aborted` is raised into the waiting fiber through the scheduler, the way
  `Async::Task#stop` does it. They used to land within a second
* Under a Fiber scheduler on Linux, a request right after an aborted one on the same Session could time out
  connecting: the new socket got the old descriptor number and the same IO wrapper, which io-event's epoll
  selector took for still registered. The wrappers are now made afresh for every request
* webmock's adapter overrides `handle_request` and does not intercept streams, nor `get_file` now
* `Response#charset` and `#decoded_body` find the charset in a lowercase `content-type` header too, as sent by HTTP/2 servers and Puma 8
* Test suite: Puma 8, Rack 3 lowercase header names in the test app
* A request body that responds to `read` (a StringIO, an `IO.pipe` reader, a `Zlib::GzipReader`) is streamed
  to the server through libcurl's read callback, sized from its `size`, from a `Content-Length` header, or sent
  chunked. It is rewound with `seek` when libcurl has to send it again on a 307/308 redirect, and a body that
  cannot be rewound raises `Patron::Error` with `curl_code` 65 instead of being silently sent empty.
  It is read with `readpartial` when it has one, so a pipe or a socket goes out as the writer writes to it
  rather than in 64KB pieces
* `put_file`, `post_file` and File bodies are sent again when a 307/308 redirect or an auth round-trip needs
  the body once more; such a request used to fail with "necessary data rewind wasn't possible"
* A StringIO request body is sent as its contents; it used to be sent as its `inspect` string

### 1.0.0

Patron 1.0 is a rewrite of the C extension for modern Ruby and modern libcurl. It follows Ivo Anjo's
guide ["Tips for updating Ruby C extensions for efficiently using Ruby 4 VM APIs"](https://github.com/ruby/ruby/blob/master/doc/efficient_extensions.md),
which has since been merged into the Ruby documentation, and his post
["Updating a C extension for a modern VM"](https://ivoanjo.me/blog/2026/09/23/updating-a-c-extension-for-a-modern-vm/).
It requires **Ruby 3.3+** and **libcurl 7.81+**.

**Transfers**

* A `Session` used inside a Fiber scheduler (`Async { }`, Falcon) yields to the scheduler while libcurl
  waits for the network instead of blocking the thread, so requests from several fibers overlap and
  `Async::Task#stop` / `with_timeout` interrupt a request cleanly. No API change, nothing to configure

* Requests are driven through libcurl's multi interface: every `Session` owns a multi handle with its own
  connection cache (connection pooling, #138), `curl_multi_perform` runs with the GVL held and only
  `curl_multi_poll` releases it, and `curl_multi_wakeup` is the unblocking function. `Thread#kill`,
  `Thread#raise`, `Timeout.timeout`, signals and interpreter exit now interrupt a request immediately
  in any phase of the transfer, including DNS resolution and connect, instead of at the next progress tick
* `Session#interrupt` aborts the request in flight from another thread immediately and raises `Patron::Aborted`
* Using one `Session` from two threads at once raises `Patron::Error` instead of corrupting memory
* Response headers and bodies are accumulated directly into Ruby Strings, no more intermediate C buffer and copy
* Multipart requests use libcurl's `curl_mime` API: field values are binary-safe, names and values are copied,
  and multipart `PUT`/`PATCH` work too
* `download_byte_limit` raises `Patron::DownloadLimitExceeded` (a subclass of `Patron::Aborted`)
* Exceptions raised inside a `progress_callback` propagate out of the request after the transfer is cleaned up;
  previously they unwound through libcurl's frames. Returning `false` from the callback aborts the request
* Every `Patron::Error` raised for a transfer carries the libcurl code as `#curl_code`
* A forked child no longer reuses the parent's libcurl handles and connections
* Cookies collected with `handle_cookies` (and TLS sessions) are kept across requests on the same
  `Session`, not only across the redirects of one request
* `enable_debug` accepts an `IO` as well as a path, writes libcurl's verbose output through Ruby, and
  never clobbers the process' stderr

**Memory and VM**

* The `Session` TypedData is write-barrier protected and compaction-aware; the request body is pinned
  only while libcurl reads it; memory size is reported to `ObjectSpace`
* The extension declares itself Ractor-safe: Patron can be used from non-main Ractors. A `Session`
  belongs to the Ractor that created it (Ruby refuses to copy, move or share one); `Response` and
  `Request` objects can be made shareable, and a frozen `Response` still decodes its body. The 0.x
  compatibility warnings are tracked per Ractor. Covered by specs on Ruby 4.0+
* Statically held exception classes are registered with the GC (they could dangle under compaction before)
* The global list of live sessions, the `at_exit` hook and the bundled `sglib.h` are gone

**Ruby API**

* `Patron::Request` keeps its setters (build one, change the URL, send it again) and also takes keyword
  arguments; any HTTP token is accepted as a verb (#180), verbs libcurl does not know natively are sent as
  custom requests, and `Marshal` now covers every attribute instead of 22 of 31
* `Session.new` takes keyword arguments
* `Response.new` takes keyword arguments (`url:`, `status:`, `redirect_count:`, `header_data:`, `body:`,
  `default_charset:`, `timings:`); a custom `response_class` must accept the same
* `default_response_charset` is now honoured as the fallback for `Response#charset`
* `Response#body` is no longer mutated by `decoded_body`/`inspectable_body`
* `Patron.libcurl_features` reports the runtime libcurl version, TLS backend and feature flags
* `Patron::Request::SSL_VERSIONS` and `HTTP_VERSIONS` list the accepted version names; `"HTTPv3"` is accepted
* `Patron::ProxyType::HTTPS` added
* `base_url` and the request path are joined as URLs, not with `File.join`
* The 0.x positional forms of `Response.new`, `Session.new` and `Session#request` still work in 1.0 with a
  deprecation warning (see `lib/patron/compat.rb` and #209); they go away in 1.1

**Removed**

* `Session#reset` (it was an alias of `interrupt`)
* `ssl_version` values `"SSLv2"` and `"SSLv3"` (refused by every supported libcurl anyway)
* Positional arguments to `Response.new`; `Request::READER_VARS`, `WRITER_VARS` and `VALID_ACTIONS` (see `Request::ATTRIBUTES`)
* Ruby < 3.3, libcurl < 7.81, and the `#if LIBCURL_VERSION_NUM` compatibility branches for libcurl 7.19 through 7.6x

**Build, packaging and tests**

* Require Ruby 3.3 or newer and libcurl 7.81.0 or newer
* Build with pkg-config when available; `--with-curl-dir` now takes precedence over a `curl-config` found on `PATH`
* Remove the dead `patron/proxy_type.rb` file; the `Patron::ProxyType` constants were always defined by the extension
* Stop shipping test fixtures and CI configuration inside the gem
* Test suite: Puma 6 and Rack 3, JSON request readback, configurable ports (`PATRON_TEST_HTTP_PORT` and friends), `PATRON_GC_STRESS=1` for GC and compaction stress runs

### 0.14.0

* Expose libcurl's transfer timings (name lookup, connect, TLS, first byte, total) as `Response#timings`
* Add `ssl_cert`, `ssl_cert_type`, `ssl_key` and `ssl_key_password` for presenting a client certificate (mutual TLS). Thanks @lenage for the original contribution in #165
* Raise `Patron::ClientCertificateError` when the client certificate or its key can't be used
* Accept a `Pathname` for `cacert`
* Fix a request whose options fail to apply (for example an option of the wrong type) leaking its headers and open files into the next request on the same `Session`
* Fix the request body being read from freed memory when `upload_data` is not a String (its `#to_s` result was not kept alive during the transfer)
* Fix multipart field names and values pointing at temporary Strings, and binary multipart values being cut at the first NUL byte
* Fix an exception raised inside `progress_callback` (including `Timeout.timeout` and `Thread#raise`) unwinding through libcurl; it is now re-raised after the transfer is aborted
* Raise `Patron::Error` when a second thread uses a `Session` that is already performing a request, instead of corrupting both requests
* Fix the progress callback being declared with `size_t` arguments where libcurl passes `curl_off_t`
* Accept `download_byte_limit` above 2 GiB, and Floats for `dns_cache_timeout`, `low_speed_time` and `low_speed_limit`
* Fix `Session#unescape` cutting the result at a `%00`, and raise instead of crashing when libcurl fails to escape or unescape
* Reject file paths containing NUL bytes for cookie files, debug output and uploads
* Raise `NoMemoryError` instead of crashing later when libcurl cannot allocate a Session's handles
* Register the exception classes the extension looks up at load time with the GC, so heap compaction (`GC.compact`, `GC.auto_compact`) cannot move them out from under `rb_raise`

### 0.13.4

* Format README a bit better using code fences
* Depend explicitly on base64 for running tests
* Remove C code used for Ruby support below < 2.4 (GVL unlock etc.) and drop support for these versions
* In tests, close Tempfiles before allowing libcurl to use them (cookie jar)
* Fix incorrect ptr type in uses of `curl_easy_escape` / `_unescape`
* Define methods on `Session` as private instance methods from C instead of privatising them from Ruby
* Speed up the /slow endpoint test
* Remove use of `curl_easy_reset`. This should fix the bug with sessions resetting each other's state during `session_free`

### 0.13.3

* Run Puma test servers in separate processes instead of threads

### 0.13.2

* Eagerly initialize libCURL handle when creating the Session instance instead of initializing it lazily
* Remove special treatment of `Session#reset` and make it the same as `Session#interrupt`

### 0.13.0, 0.13.1

* Permit timeouts to be set as a Float of seconds and use `CURLOPT_(CONNECT)TIMEOUT_MS` instead of `CURLOPT_(CONNECT)TIMEOUT` so that
  sub-second timeouts can be configured, which is useful for performant services using accelerated DNS resolution.
* Remove the restriction that `Session#timeout` should be non-zero - a timeout set to 0 means "no timeout" in libCURL

### 0.12.1

* Ensure HTTP2 response headers/status lines are correctly handled

### 0.12.0

* Replace StringScanner in HeaderParser with StringIO, fix Webmock regression when the headers string would
  not have an empty CRLF-terminated line at the end - which would cause the parser to return a nil.
* Added `Session#dns_cache_timeout` as a config option for CURLOPT_DNS_CACHE_TIMEOUT

### 0.11.1

* Make sure StringScanner is available to HeaderParser.

### 0.11.0

* Added `Session#progress_callback` which accepts a callable object, which can be used to report session progress during request
  execution.
* Fixed parsing of response headers when multiple responses are involved (redirect chains and HTTP proxies)

### 0.10.0

* Added `Session#low_speed_time` and `Session#low_speed_limit`. When used, they will force libCURL to raise
  a timeout if a certain speed limit is not met performing the request. These can be used for better timeout
  handling. These are available in all libCURL versions. See https://curl.haxx.se/libcurl/c/CURLOPT_LOW_SPEED_TIME.html
  and https://curl.haxx.se/libcurl/c/CURLOPT_LOW_SPEED_LIMIT.html

### 0.9.1

* Added ssl_version options `TLSv1_1`, `TLSv1_2`, `TLSv1_3` for explicitly forcing the SSL version
    * requires the appropriate versions of libCURL and OpenSSL installed to support these new options 
    * reference: https://curl.haxx.se/libcurl/c/CURLOPT_SSLVERSION.html
* Added a new `:http_version` option with `HTTPv1_1` and `HTTPv2_0` values to explicitly set the HTTP version of HTTP/1.1 or HTTP/2.0
    * requires the appropriate versions of libCURL and OpenSSL installed to support these new options 
    * reference: https://curl.haxx.se/libcurl/c/CURLOPT_HTTP_VERSION.html
* Updates the gem release procedure for more convenience, using the updated Rubygems.org tasks
* Update a few minor dependencies and documentation to be Ruby 2.4.1-compatible, add 2.4.1. to Travis CI matrix
* Add `Session#download_byte_limit` for limiting the permitted download size.
  This can be very useful in dealing with untrusted download sources, which might attempt
  to send very large responses that would overwhelm the receiving client.
* Add `Patron.libcurl_version_exact` which returns a triplet of major, minor and patch libCURL version numbers. This can be used
  for more fine-grained matching when using some more esoteric Curl features which might not necessarily be available on libCURL
  Patron has been linked against.

### 0.8.0

* Add `Response#inspectable_body`, `Response#decoded_body`. `decoded_body` will atempt to decode
  the HTTP response into your internal encoding, using the charset header that the server has
  provided. Note that this operation may fail - if the server said that the body is in a certain
  encoding, but this is then overridden with, say, `meta` elements in the HTML Patron is _not_
  going to parse the HTML to figure out how to decode.

### 0.7.0

* Allow Ruby File objects to be passed as `data` to `Session#put`, `Sesion#post` etc.

### 0.6.5

* Prevent libCURL from doing requests to non-HTTP/HTTPS URLs, and from following redirects to such URLs

### 0.6.4

* Set the default User-Agent string, since some sites require it (like the Github API).
* Add Response#ok? and Response#error? for cleaner branching on the returned Response objects
* Explain a segfault with SSL in forked processes on OSX, document the way to avoid the issue
* Fix segfault when attempting multiple post requests with multipart (#119)

### 0.6.3

* Fix timeout when uploading a body using all verbs except POST
* Add PATCH HTTP verb support
* Populate the curl state object from the reader methods of `Request`

### 0.6.1

* Fix compilation on older versions of libCURL
* Fix cookie jar files not being saved after request
* Reformat the gem documentation to YARD, document a few behaviors

### 0.6.0

* Add `Patron::Session#automatic_content_encoding` for automatic deflate handling via `Accept`/`Content-Encoding`

### 0.5.1

* Allow customizing the class used for the response (now uses `Session#response_class` to determine the class at runtime)
* Do not fail body decoding if the charset name set in the header is invalid

### 0.5.0

* Optimise response header parsing
* Fix a bug with `Session#base_url` being empty
* Fix memory corruption when Ruby would free a Patron buffer uninteltionally
* Modernize the wrapper for request execution, unlock the GVL if possible using the C function native to the version of Ruby we build on
* Add an option to force CURL to only use IPv4 (`Session#force_ipv4`)
* Fix a few bugs with base_url concatenation
* Support options- and block-constructor for `Session.new`
* Allow the `Request` object to be customized

### 0.4.20

* Revert the HTTP verb to be a Symbol, but allow uppercase versions

### 0.4.19

* Add an option to set `Session#ssl_version` (uses a String as value)
* Fix `Session#insecure`
* Add request body support for DELETE requests
* Add support for default headers via `Session#headers`
* Allow customizing the CA root file for SSL requests via `Session#cacert`
* Add gzip encoding support by setting explicit headers
* Allow `Session#base_url` to be overridden on a per-request basis
* Use binary mode flags in `fopen()` for `get_file` to improve Windows compatibility

### 0.4.18

* Handle GET request body via buffers, not via post fields

### 0.4.17

* Use libCURL for doing URL encoding
* Add `Session#interrupt`, which can be used to stop the request/response from another thread
* Add `Session#reset` to explicitly clear out the libCURL state
* Use sglib to register all running CURL sessions, to allow them to terminate rapidly when the host Ruby process exits abruptly, via interrupt or otherwise
* Use a test server in an external process when running rspec
* Ensure responses that are not text do not force response body decoding
* Improve thread blocking region handling during requests

### 0.4.17

* Tweak response decoding

### 0.4.15

* Remove rvm/rbenv service files from the repo
* Encode the response attributes based on the response charset
* Fix urlencode for Ruby 1.9 compatibility
* Enable Hash as argument for `Session#post`, which will be form-encoded
* Allow "timeout" and other options to be overridden at request instantiation

### 0.4.14

* Fix ignore_content_length/ignore_content_size inconsistency
* Fix a few OSX compilation snags, do not force ARCHFLAGS

### 0.4.13

* Add `Session#ignore_content_length`

### 0.4.12

* Add `:query` option to `Session#request`, encode query parameters from a Hash of options when doing `Session#get`

### 0.4.11

* Add URL encoding when an action is a POST
* Upgrade build system and rspec

### 0.4.10

* Make the curl buffer size advisory customizable.
* Add SOCKS proxy support
* Add `Session#enable_debug` that will write debug info to a file or to STDERR

### 0.4.9

* Use rb_hash_foreach for better jRuby/Rubinius compat

### 0.4.8

* Remove Rubyforge build tasks
* Run the test server under 1.8 if the main test runs under 1.8
* Fix incorrect usage of `rb_define_const`

### 0.4.7

* Fix incorrect usage of `rb_define_const`
* Preserve multiple headers with the same name (like `Set-Cookie`)
* Set `Expect` in the request to an empty string, to prevent upload hangs
* Fix a call to `rb_raise` when raising exceptions

### 0.4.5

* Fix use with threads on 1.9.1
* Specify connection timeout in seconds, not in millis
* Default max redirects to 5

### 0.4.4

* Fix a string comparison bug in `enable_cookie_session()`
* Raise an ArgumentError if no data or filename is provided to PUT or
POST

### 0.4.3

* Add `Session#insecure` to bypass cert validation (defaults to off)
* Add a blocking region for 1.9 GIL
* Allow setting `Session#timeout` to `nil` to disable timeouts outright

### 0.4.2

* Fix rubyforge release tasks
* Add simple cookie handling
* More 1.9 compatibility
* Set a default `Session#auth_type` to be HTTP Basic (`:basic`)

### 0.4.1

* Add HTTP Digest authentication support
* Allow `Request` to use a Hash for body, using options

### 0.4.0

* Documentation tweaks
* Add support for the COPY HTTP verb
* Make sure C helper functions are static
* Make `Session#request` public
* Add `get_file` to write the response body to a file outside of the Ruby heap
* Add initial HTTP prox suport
* Add license, copyright

### 0.3.0

* Add connection timeout support

### 0.2.0

* Initial tagged release

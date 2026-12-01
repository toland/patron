# Patron

[![Tests](https://github.com/toland/patron/actions/workflows/ci.yml/badge.svg)](https://github.com/toland/patron/actions/workflows/ci.yml)

Patron is a Ruby HTTP client library based on libcurl. It does not try to expose
the full "power" (read complexity) of libcurl but instead tries to provide a
sane API while taking advantage of libcurl under the hood.

## Usage

First, you instantiate a Session object. You can set a few
default options on the Session instance that will be used by all subsequent
requests:

```ruby
sess = Patron::Session.new
sess.timeout = 10
sess.base_url = "http://myserver.com:9900"
sess.headers['User-Agent'] = 'myapp/1.0'
```

You can set options with a hash in the constructor:

```ruby
sess = Patron::Session.new(timeout: 10,
                           base_url: 'http://myserver.com:9900',
                           headers: {'User-Agent' => 'myapp/1.0'})
```

Or the set options in a block:

```ruby
sess = Patron::Session.new do |patron|
  patron.timeout = 10
  patron.base_url = 'http://myserver.com:9900'
  patron.headers = {'User-Agent' => 'myapp/1.0'}
end
```

Output libcurl's verbose log to a file, to any IO, or to `$stderr` when called without arguments:

```ruby
sess.enable_debug "/tmp/patron.debug"
sess.enable_debug $stdout
```

The Session is used to make HTTP requests.

```ruby
resp = sess.get("/foo/bar")
```

Requests return a Response object:

```ruby
if resp.status < 400
  puts resp.body
end
```

`resp.headers` is a Hash of the response headers whose lookups ignore the case of the name, since the
casing is the server's to pick: HTTP/2 and HTTP/3 send header names lowercase, as does Puma 8 over
HTTP/1.1, while most other servers still capitalize them. The keys themselves stay as they came in, so
iterating or printing them shows you what was actually on the wire:

```ruby
resp.headers["Content-Type"] # finds the header the server sent as "content-type" just as well
resp.headers.keys            # => ["content-type", "x-request-id"], however the server spelled them
```

A header that arrived more than once (`Set-Cookie`, typically) comes back as an Array of its values in
order, even when the server varied the casing between them. The casing is kept rather than folded away
because it can be data and not just a debugging aid - a signing scheme that covers header names signs the
names it was handed. Only one header per name is kept, whatever the casing it gets written under, and
everything that builds a new collection out of the headers (`merge`, `select`, `slice`, ...) hands back
another case-insensitive `Patron::Headers`, while `to_h` is the way out to a plain Hash.

The GET, HEAD, PUT, PATCH, POST and DELETE operations have their own methods, and any other
HTTP verb can be sent through `request`:

```ruby
sess.put("/foo/baz", "some data")
sess.delete("/foo/baz")
sess.request(:propfind, "/foo", {"Depth" => "1"})
```

A failed transfer raises a subclass of `Patron::Error` (`Patron::TimeoutError`, `Patron::ConnectionFailed`,
`Patron::HostResolutionError` and so on). Every such error carries the libcurl error code as `curl_code`.

You can ship custom headers with a single request:

```ruby
sess.post("/foo/stuff", "some data", {"Content-Type" => "text/plain"})
```

A request body can be a String, a File (uploaded straight from disk by libcurl) or anything that
responds to `readpartial` or `read`, which is streamed. With `readpartial` a pipe or a socket goes out
as soon as something is written to it. A body without a `size` goes out with chunked transfer-encoding,
unless you pass a `Content-Length` header:

```ruby
reader, writer = IO.pipe
Thread.new { 3.times { |i| writer.write("line #{i}\n") }; writer.close }
sess.put("/foo/log", reader)
sess.post("/foo/stuff", StringIO.new("some data"))
```

If the body has to be sent again (a 307 redirect, say) Patron rewinds it with `seek`,
and a body that can't be rewound, like a pipe, fails the request with a `Patron::Error`.

libcurl's transfer timings are available on the response, in seconds since the request started:

```ruby
resp = sess.get("/foo/bar")
resp.timings # => {namelookup: 0.001, connect: 0.012, appconnect: 0.045, pretransfer: 0.045,
             #     starttransfer: 0.210, redirect: 0.0, total: 0.214}
```

To authenticate with a client certificate (mutual TLS), point Patron at a PKCS#12 bundle:

```ruby
sess.ssl_cert = "/path/to/client.p12"
sess.ssl_cert_type = "P12"
sess.ssl_key_password = "secret"
```

or at a PEM certificate with a separate private key:

```ruby
sess.ssl_cert = "/path/to/client.pem"
sess.ssl_key = "/path/to/client_key.pem"
sess.ssl_key_password = "secret" # if the key is encrypted
```

If the certificate or key can't be loaded (wrong password, missing file) the request raises `Patron::ClientCertificateError`.
This depends on the TLS library libcurl is built against: with GnuTLS these surface as a plain `Patron::Error`.
Client certificates are tested with the OpenSSL and LibreSSL backends - libcurl's Secure Transport backend
can't load a PEM certificate from a file at all.

The certificate and key can also be given as they are, with no file on disk, if libcurl's TLS
backend supports that (OpenSSL does):

```ruby
sess.ssl_cert_blob = File.read("/path/to/client.pem")
sess.ssl_key_blob = File.read("/path/to/client_key.pem")
```

`ssl_verify_hostname = false` accepts a certificate issued for another host name while still checking
who signed it.

### Trusting your own CAs

There are two ways to tell a Session which CAs to trust, and they exclude each other: assigning one
clears the other, and giving both to `Session.new` or to one request raises `ArgumentError`.

The first is what libcurl takes natively, and the one to use: `cacert` is a PEM bundle, `capath` a
directory of hashed certificates (as `openssl rehash` leaves it), `cacert_blob` the PEM text itself.
`cacert` and `capath` can go together.

```ruby
sess.cacert = "/etc/ssl/private-ca.pem"
sess.capath = "/etc/ssl/private-cas"
sess.cacert_blob = ENV.fetch("PRIVATE_CA_PEM")
```

The second is `cert_store`, an `OpenSSL::X509::Store`, for when that is all you have:

```ruby
sess.cert_store = store # cacert, capath and cacert_blob are nil now
sess.cacert = "/etc/ssl/private-ca.pem" # and cert_store is nil again
```

It costs more, because libcurl can't take a store, and Ruby can't list what a store holds (a store
filled with `add_path` or `set_default_paths` only looks certificates up while it verifies). So:

* Before the first request to a host, the Session makes a TLS handshake of its own to fetch the
  server's certificates (`Session#peer_certificates`), sends nothing over that connection and closes it.
* The store verifies those certificates in Ruby, with its flags, CRLs and `verify_callback`. If it
  refuses them the request raises `Patron::CertificateVerificationError` and is never sent.
* The CA the store vouched for them with goes to libcurl as the only CA to trust, and libcurl verifies
  the real connection against it as usual, host name included.
* The answer is remembered per store and host in the Session, so later requests skip the extra
  handshake. A certificate the server switches to later is checked by libcurl against that CA, not by
  the store again, unless it fails - then the store is asked once more.
* It needs a libcurl TLS backend that reports the server's certificates and takes CAs from memory.
  OpenSSL does both.

## Streaming responses

`Session#stream` (and `get_stream`, `post_stream`, `put_stream`, `patch_stream`) yields the response as
soon as its head has arrived, and the block receives the body by reading from it. Nothing is buffered
meanwhile: every read drives libcurl until some bytes have arrived. `timeout` still bounds the whole
transfer, so set it to 0 and use `read_timeout` to bound the wait for each next piece:

```ruby
stats = sess.get_stream("/events", { "Accept" => "text/event-stream" }, timeout: 0, read_timeout: 30) do |stream|
  raise "Unexpected #{stream.status}" unless stream.ok? && stream.content_type == "text/event-stream"
  stream.each_line do |line|
    puts line.force_encoding(Encoding::UTF_8)
  end
end
stats.complete?  # => true when the body was received to its end
stats.timings    # the same Hash as Response#timings
stats.trailers   # chunked or HTTP/2 trailers, {} when none
```

> Note that there is also a proper client for SSE, see below.

`read(length, buffer)` and `readpartial(length, buffer)` fill a String you own, so copying a body
somewhere allocates nothing per chunk. `IO.copy_stream` uses exactly that, into a File or anything
with `write`:

```ruby
sess.get_stream("/large.bin") do |stream|
  raise "Too big" if stream.content_length && stream.content_length > 1024 * 1024 * 1024
  File.open("large.bin", "wb") { |file| IO.copy_stream(stream, file) }
end
```

`content_length` is already an Integer, or nil when the response did not say how long its body is -
which is the case for a chunked HTTP/1.1 response and for a streamed HTTP/2 one, so the guard above
has to let an unknown length through rather than take `nil.to_i` for a zero. `stream.sized?` is that
question on its own, for when you want to refuse what you cannot measure up front:

```ruby
raise "Refusing a body of unknown length" unless stream.sized?
```

Leaving the block early (`break`, `return`, an exception) aborts the transfer and closes its connection;
call `stream.drain!` first to receive and discard the rest and keep the connection. Using the stream after
its block raises `IOError`. The block is mandatory, and the `Session` is busy while it runs. Under a Fiber
scheduler use `each` and `each_line` with a block rather than an external `Enumerator`.

### Server-sent events

`Patron::SSEClient` reads a `text/event-stream` on top of `stream`, and reconnects the way a browser's
EventSource does: after the retry interval (the server's `retry:` field wins), sending `Last-Event-ID`.

```ruby
client = Patron::SSEClient.new(
  "https://example.com/stream",
  headers: { "Authorization" => "Bearer ..." },
  idle_timeout: 45,     # seconds of silence before reconnecting
  retry: 3,             # seconds between reconnects until the server sends a retry field
  max_reconnects: nil,  # nil: forever
  last_event_id: nil,   # resume from a stored id
  session: nil          # or a configured Patron::Session: TLS, proxy, auth, cookies, base_url
)

# each_event will start the request and keeps listening as long
# as the server keeps sending
client.each_event do |event|
  event.type  # "message" unless the server sent an event: field
  event.data  # data: lines joined with "\n", UTF-8
  event.id
  break if event.type == "done"
end
client.last_event_id  # to persist between process runs
```

`new` connects to nothing: it only holds on to the settings. `each_event` is what opens the stream, and it is
a blocking loop rather than a handler you install - it issues the GET, then reads the response and yields
every event to your block as the bytes arrive, returning only when the block breaks, the server answers 204,
`close` is called or the reconnects run out. Your block runs inside that read loop, so a slow block slows the
reading down and the server feels it as backpressure on the connection; nothing is being received while there
is no block there to receive it, so there is no window in which events pile up or get missed for want of a
handler. This is the one place where the client is not like a browser's `EventSource`, which connects as soon
as it is constructed and calls `onmessage` whenever an event turns up afterwards.

A 204 ends `each_event`. Any other status than 200, or another Content-Type, raises
`Patron::SSEClient::UnexpectedResponse` with the `status`, `headers` and first 4 KB of `body`, since retrying
a 503 is the application's call. An event that is not valid UTF-8 raises `Patron::SSEClient::InvalidEncoding`
and ends the stream, where a browser would substitute U+FFFD. `client.close` from another thread or fiber makes
`each_event` return.

The client only issues GETs, like an `EventSource`. For an event stream that answers a POST, which is how the
LLM completion APIs stream, run the same parser over the body yourself:

```ruby
session.post_stream("/v1/chat/completions", body.to_json, headers) do |stream|
  raise "status #{stream.status}" unless stream.status == 200
  Patron::SSEClient.parse(stream) do |event|
    break if event.data == "[DONE]"
    print JSON.parse(event.data).dig("choices", 0, "delta", "content")
  end
end
```

`Patron::SSEClient.parse` takes anything with `readpartial`, so a file or a socket works as well as a
`ResponseStream`, and returns the last event ID it saw.

## Threading

A `Patron::Session` performs one request at a time and must not be shared between threads: each `Session`
owns its own libcurl handles and buffers, and using it from two threads at once raises `Patron::Error`.
Patron releases the GVL (the global VM lock) whenever it waits for the network, so using one `Session`
per thread gives you real parallelism.
For sharing a pool of sessions between threads we recommend the excellent [connection_pool](https://rubygems.org/gems/connection_pool) gem by Mike Perham.

```ruby
patron_pool = ConnectionPool.new(size: 5, timeout: 5) { Patron::Session.new }
patron_pool.with do |session|
  session.get(...)
end
```

Sharing Session objects between requests will also allow you to benefit from persistent connections (connection reuse), see below.

## Persistent connections

Every `Session` owns a libcurl multi handle with its own connection cache, plus a share handle for
cookies, DNS entries and TLS sessions. If you create the Session once and use it for multiple requests
to the same hostname/port/protocol, the connection gets reused, following libcurl's rules on
[connection reuse.](https://everything.curl.dev/libcurl/connectionreuse.html)

## Interrupting requests

A request in flight can be aborted from another thread with `Session#interrupt`, after which the
request raises `Patron::Aborted`. `Thread#kill`, `Thread#raise`, `Timeout.timeout` and signals interrupt
a request the same way, immediately and in any phase of the transfer, including DNS resolution and
connecting. A `progress_callback` that returns `false` aborts the request as well, and an exception
raised inside the callback propagates out of the request once libcurl is done with it.

## Fibers and the async gem

When a Fiber scheduler is installed for the current thread (as inside `Async { }`), Patron hands the
wait for the network to the scheduler instead of blocking the thread, so requests from several fibers
overlap and other fibers keep running while one waits:

```ruby
Async do |task|
  pages = urls.map { |url| task.async { Patron::Session.new(timeout: 10).get(url) } }.map(&:wait)
end
```

Each fiber needs its own `Session`, just like each thread does. `Async::Task#stop` and
`Task#with_timeout` interrupt a request in flight the same way `Thread#kill` and `Timeout` do, and
`Session#interrupt` and `SSEClient#close` from another fiber reach the waiting one at once.

## Faraday

Patron comes with its Faraday adapter, which replaces the `faraday-patron` gem (remove that one
from your Gemfile). It needs Faraday 2:

```ruby
require "patron/faraday"

conn = Faraday.new("https://example.com") do |f|
  f.adapter :patron
end
```

or `Faraday.default_adapter = :patron` to use it everywhere. Connections are kept alive between
requests, and one Faraday connection can be shared by threads and fibers: the adapter keeps a pool
of Sessions and each request takes one of its own. Streaming with `on_data` hands over the body as
it arrives, and the callback gets the env with the status and the headers already in it.

The adapter behaves like Faraday's default Net::HTTP adapter does: it does not follow redirects,
`open_timeout` and `read_timeout` are 60 seconds unless set (the read timeout bounds the wait for
each next piece of the response, not the whole transfer), the body is decompressed, and a proxy is
only used when Faraday says so - Faraday reads `http_proxy` and friends itself. Anything else a
Session can do goes in a block, which is called with every new Session:

```ruby
conn = Faraday.new("https://example.com") do |f|
  f.adapter :patron do |session|
    session.http_version = "HTTPv2_TLS"
    session.download_byte_limit = 50 * 1024 * 1024
  end
end
```

Options Faraday sets on the connection or the request take precedence over the block. Up to 8
idle Sessions are kept (`f.adapter :patron, max_idle_sessions: 32` for more), and cookies, if you
turn them on in the block, are kept per Session.

What the adapter can't do: `ssl.max_version`, `ssl.ciphers`, `write_timeout`, `bind` and parallel requests. A
Content-Encoding libcurl doesn't know fails the request, where Net::HTTP would hand over the
encoded body; turn `automatic_content_encoding` off in the block for servers that send those.

Besides its own specs, CI runs Faraday's integration specs - against httpbin, two proxies and an
HTTPS server of their own - with Patron as the default adapter. To run them locally you need Docker:

```
docker compose -f spec/faraday_integration/compose.yml run --rm specs
```

### Trusting your own CAs with Faraday

Give libcurl the CA certificates the way it takes them natively: a PEM bundle, or a directory of
hashed certificates (as `openssl rehash` or `c_rehash` leaves it). `ssl.cert_store` takes either path,
or the PEM text of a bundle, and `ca_file` and `ca_path` do the same:

```ruby
Faraday.new(url, ssl: { cert_store: "/etc/ssl/private-ca.pem" })     # same as ca_file:
Faraday.new(url, ssl: { cert_store: "/etc/ssl/private-cas" })        # same as ca_path:
Faraday.new(url, ssl: { cert_store: ENV.fetch("PRIVATE_CA_PEM") })   # PEM text, nothing on disk
```

Only these CAs are trusted then, not the system ones. If you build an `OpenSSL::X509::Store` from
files today, pass those files instead - that is the recommended way, and it costs nothing extra.

An `OpenSSL::X509::Store` works too, as a fallback for when you have nothing else. It becomes the
Session's `cert_store`, with the extra handshake per host described in
[Trusting your own CAs](#trusting-your-own-cas) above, and a store that refuses the server raises
`Faraday::SSLError`:

```ruby
store = OpenSSL::X509::Store.new
store.add_file("/etc/ssl/private-ca.pem")
store.flags = OpenSSL::X509::V_FLAG_CRL_CHECK
store.add_crl(crl)
Faraday.new(url, ssl: { cert_store: store })
```

If `ca_file` or `ca_path` is given along with a store, those are used and the store is not.

## Ractors

Patron works from non-main Ractors, so Ractors give you parallelism for the Ruby side of your
requests as well, not just for the waits. A `Session` belongs to the Ractor that created it: Ruby refuses
to copy, move or share one (`Ractor::Error`), so create the `Session` inside the Ractor and ship
`Response` objects out. A worker pool looks like this on Ruby 4.0:

```ruby
results = Ractor::Port.new
workers = 4.times.map do
  Ractor.new(results) do |results|
    session = Patron::Session.new(timeout: 10)
    while (url = Ractor.receive)
      results << Ractor.make_shareable(session.get(url))
    end
  end
end
urls.each_with_index { |url, i| workers[i % workers.size].send(url) }
responses = urls.size.times.map { results.receive }
```

`Ractor.make_shareable` on the `Response` is optional: it saves copying the body when the Response crosses
over, and a shareable (frozen) `Response` still decodes its body. A `Patron::Error` raised inside the
Ractor comes out of `Ractor#value` as the `cause` of a `Ractor::RemoteError`, `curl_code` and all.
`Patron::Request` objects can be made shareable and used from any Ractor too.

## How the GVL is handled

Patron drives libcurl through its multi interface. The part of libcurl that moves bytes
(`curl_multi_perform`) runs with the GVL held, which is what makes it safe to run your progress callback
and to write straight into Ruby Strings from inside libcurl. Whenever libcurl has nothing to do but wait
for the network, Patron releases the GVL (`curl_multi_poll`), so other Ruby threads run in parallel with
the transfer, and that wait is what Ruby interrupts when it needs the thread back.

## Requirements

Patron 1.0 and up requires Ruby 3.3 or newer and libcurl 7.81.0 or newer (Ubuntu 22.04 and up,
Debian 12 and up, any current macOS). The 0.x versions support older Rubies and stay on the `v0.x` branch.

You will have to install the libcurl development package on Debian or Ubuntu (`libcurl4-openssl-dev`),
Alpine (`curl-dev`) and the like. The build looks libcurl up through `pkg-config`, then `curl-config`,
then the default include and library paths. To build against a specific libcurl, for example
Homebrew's OpenSSL-backed one instead of the SecureTransport-backed one macOS ships:

    $ gem install patron -- --with-curl-dir=$(brew --prefix curl)

or, for every Bundler-driven install:

    $ bundle config build.patron --with-curl-dir=$(brew --prefix curl)

In a checkout of this repository, `bundle exec rake compile && bundle exec ruby script/smoke` is a
one-second check of whichever libcurl you have just built against: it loads the extension, maps a refused
connection, reads a streamed body in small pieces (which is what makes a transfer pause and resume) and
does it all again in a forked child. Useful for a libcurl the suite never gets run against - one you built
yourself, or the one your distro ships. `bundle exec rake` is still the real coverage.

The SecureTransport backend of the macOS system libcurl cannot load PEM client certificates,
and [older versions of it crash](https://github.com/curl/curl/issues/788) when doing HTTPS in a forked
subprocess, so the Homebrew libcurl is the better choice on macOS.

One libcurl version is worth avoiding: **8.16.0** ends a paused transfer with `CURLE_AGAIN` ("Socket not
ready for send/recv") rather than completing it, which breaks every streamed response that is read in
smaller pieces than libcurl delivers them - `Session#stream`, `get_file` and `SSEClient` with it, since
reading a part of the body is what pauses the transfer. It is an
[upstream regression](https://github.com/curl/curl/issues/19334) in that one release, fixed two days later
in 8.17.0 ("cw-out: fix EAGAIN handling on pause"); 8.15.0 and earlier are fine, and so is everything from
8.17.0 on. Patron does not work around it, so upgrade libcurl if `Patron.libcurl_version` says 8.16.0.

## Installation

    gem install patron

Copyright (c) 2008 The Hive

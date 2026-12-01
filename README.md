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

A `Patron::Session` performs one request at a time and must not be used from two threads at once: each `Session`
owns its own libcurl handles and buffers, and doing so raises `Patron::Error`. It may move between threads,
though, as long as two never use it at the same time, and Patron releases the GVL (the global VM lock) whenever
it waits for the network, so a `Session` per thread gives you real parallelism. `Patron::Pool` hands Sessions
to threads one at a time:

```ruby
PROVIDER = Patron::Pool.new(size: 8, timeout: 2) do
  Patron::Session.new(base_url: "https://api.provider.com", timeout: 5)
end

PROVIDER.with do |session|
  session.get("/accounts/1")
end
```

`with` checks a Session out for the block and back in afterwards, and raises `Patron::Pool::Timeout` when no
Session comes free within `timeout` seconds. Members are built by the block, lazily, up to `size`. The
[connection_pool](https://rubygems.org/gems/connection_pool) gem works just as well for this if you already
use it. Either way, a Session that lives on between requests keeps its connections open, see below.

A checked-out Session can run several requests at once as a pack, see [Parallel requests](#parallel-requests).

A pack is bound a little tighter than the Session it came from: it belongs to the thread that started it. A
`Transfer` cannot be joined from another thread while the pack is in flight - that raises `Patron::Error`
("The pack belongs to another thread") - so a pack is not a work queue to hand out to worker threads. Once
every transfer is done the Session is free again, and the next round on the same pack may be started and
joined by whichever thread holds the Session then.

## Persistent connections

Every `Session` owns a libcurl multi handle with its own connection cache, plus a share handle for
cookies, DNS entries and TLS sessions. If you create the Session once and use it for multiple requests
to the same hostname/port/protocol, the connection gets reused, following libcurl's rules on
[connection reuse.](https://everything.curl.dev/libcurl/connectionreuse.html)

### Keeping connections warm

A pool of Sessions is a pool of connections, and a connection that is already open saves the DNS lookup, the
TCP handshake and the TLS handshake on the next request: often most of the request's time. Three things
stand between you and connections that are actually warm when you need them, and Patron has a knob for each.

libcurl closes a cached connection that has been idle for more than 118 seconds, so a pool that was warm
before a lull is cold after it. `max_connection_age` raises that limit; `max_connection_lifetime` caps how long
a connection is reused at all; `tcp_keepalive` has the kernel probe an idle connection every so many seconds,
so that a NAT or a load balancer does not drop it as dead. `resolve` pins a host name to an address and skips
DNS entirely. All four are Session defaults and `Request` attributes, like `timeout`:

```ruby
session = Patron::Session.new(
  base_url: "https://api.provider.com",
  max_connection_age: 3600,        # seconds; libcurl's default is 118
  max_connection_lifetime: 86_400, # seconds since the connection was made
  tcp_keepalive: 30,               # probe interval in seconds, or true for 60
  resolve: { "api.provider.com:443" => "203.0.113.7" }
)
```

`warm_up` opens the connection before the first real request, with a HEAD whose response is thrown away, and
`Response#connection` tells you afterwards what happened:

```ruby
session.warm_up("/health")
response = session.get("/accounts/1")
response.connection.http_version    # => "HTTP/2"
response.connection.ip              # => "203.0.113.7"
response.connection.new_connections # => 0, the warmed-up connection served it
response.connection_reused?         # => true
```

`Response#connection` is a frozen `Patron::ConnectionInfo` with `http_version`, `ip`, `port`, `new_connections`
and `reused?`; `TransferStats` has the same. It is `nil` on a Response that did not come from libcurl, such as a
webmock stub. `Response#timings` shows the same thing in seconds: `connect` and `appconnect` are zero on a
reused connection.

A `Patron::Pool` warms all its members at once, and can keep them warm. A load balancer's idle timeout is
often shorter than your lulls (60 seconds on an AWS ALB by default), and no libcurl option reaches across it;
`keep_warm` starts a thread that HEADs the members that have sat idle for `every` seconds:

```ruby
PROVIDER = Patron::Pool.new(size: 8) do
  Patron::Session.new(base_url: "https://api.provider.com", max_connection_age: 3600, tcp_keepalive: 30)
end
PROVIDER.warm_up("/health")                 # makes all 8 members and connects each of them
PROVIDER.keep_warm(every: 50, path: "/health")

PROVIDER.stats                              # => { size: 8, created: 8, available: 8, waiting: 0 }
PROVIDER.shutdown                           # ends the keeper, drops the members as they come back
```

Members that are checked out while `warm_up` or the keeper runs are left alone. Sessions already survive a
`fork`, so a pool made before Puma forks its workers needs no hook: each worker opens its own connections on
first use, or on its own `warm_up`.

## Parallel requests

Requests that do not depend on each other can go out together. `Session#multi` returns a
`Patron::Multi`, a pack with the same verb methods, defaults, headers and cookie jar as the Session it came
from. Every verb call starts its request right away (on a warm connection it is on the wire before the call
returns) and hands back a `Patron::Transfer`: the request in flight, which you hold on to, join, and take the
response out of. `join` on a transfer drives the whole pack until that one is done, like `Thread#join`;
`join_all` on the pack drives until all of them are.

```ruby
multi   = sess.multi
account = multi.get("/accounts/#{id}")
orders  = multi.get("/accounts/#{id}/orders")
audit   = multi.post("/audit", event: "viewed", account: id)

account.join.response.body
orders.join.response.status
multi.join_all           # for audit and anything else still in flight
```

The three requests take as long as the slowest one, not the sum, and towards an HTTP/2 server they all
share one connection. A `Transfer` knows where it stands:

```ruby
account.done?        # finished, one way or the other
account.succeeded?   # done, and the Response is there
account.failed?      # done, and account.error has the Patron::Error
account.join         # blocks until this one is done, driving the whole pack meanwhile. Returns self,
                     # or raises the request's Patron::Error if it failed, like Thread#join does
account.join(2)      # the same, but gives up after two seconds and returns nil, like Thread#join(limit)
account.response     # the Response; raises the request's Patron::Error if it failed,
                     # and Patron::InFlight if it is not done yet
account.error        # the Patron::Error, or nil
account.request      # the Patron::Request it was built from
account.interrupt    # aborts just this one; it then fails with Patron::Aborted
```

`join_all` does not raise when a request fails, since there is no one error to raise and raising one would hide
the others, which is why it is not called `join`. The error surfaces where you join or read that transfer:

```ruby
limits = multi.request(:get, "/accounts/#{id}/limits", {}, timeout: 2)
begin
  limits.join.response.body
rescue Patron::TimeoutError
  nil
end

multi.join_all
multi.select(&:failed?).each { |transfer| logger.warn("#{transfer.request.url}: #{transfer.error.message}") }
```

`Patron::InFlight` is not a `Patron::Error`: asking for a response before joining is a mistake in the
program, not a failure of the request, and `rescue Patron::Error` must not swallow it.

A `Multi` is `Enumerable` over its transfers in completion order, and `each` drives the pack itself, so no
`join_all` is needed before it. The block runs between libcurl's own iterations, never inside one, so it may do
anything:

```ruby
multi = sess.multi
urls.each { |url| multi.get(url) }
multi.each do |transfer|
  next if transfer.failed?
  File.binwrite(File.basename(transfer.request.url), transfer.response.body)
end
```

The block form of `multi` yields the pack, calls `join_all`, and returns it. `transfers` is every transfer in the order
it was added, which pairs well with `zip`:

```ruby
pack = sess.multi { |m| urls.each { |url| m.get(url) } }
urls.zip(pack.transfers).each { |url, transfer| puts "#{url}: #{transfer.response.status}" }
```

Requests built elsewhere, with `build_request` or taken from a finished transfer, are added with `<<`, which
also returns the `Transfer`. Per-request options such as `timeout:`, `download_byte_limit:` and
`progress_callback:` apply to that request alone, and `max_connections:` on `multi` caps the connections the
pack may open, which matters toward HTTP/1.1 servers that do not multiplex:

```ruby
multi = sess.multi(max_connections: 4)
transfers = ids.map { |id| multi << sess.build_request(:get, "/items/#{id}", timeout: 2) }
multi.join_all
```

The Session is busy from the first verb call until every transfer of the pack is done, the same way it is
busy during a single request, so another thread or fiber using it raises `Patron::Error` as usual. Once all
are done the Session is free again, for plain requests or for another round on the same pack. `close` ends a
pack early, aborting what is still in flight. `Session#interrupt` and `Multi#interrupt` abort every transfer
in the pack, and `Thread#raise`, `Timeout.timeout` and `Async::Task#stop` interrupt a `join` the way they
interrupt a single request. The bodies of buffered transfers are received into memory, each bounded by its
`download_byte_limit`.

One fiber drives a pack. `join`, `join_all` and `each` all drive it, and Patron enforces that a single one of
them is doing so at a time: a second thread raises `Patron::Error` ("The pack belongs to another thread"), and
a second fiber of the same thread - a sibling task in a reactor, typically, starting while the first is parked
waiting for the network - raises `Patron::Error` ("already being driven by another fiber of this thread")
rather than quietly advancing the same transfers and racing over which of them sees one complete. The driving
fiber may re-enter, so joining a transfer from inside an `each` block is allowed.

Gems that wrap `Session#request` do not see pack requests. A verb call on a pack goes through `Multi#add`
and straight onto libcurl's multi handle, so sniffer, newrelic_patron and webmock instrument, record and
stub plain requests only - a pack is invisible to them, including to webmock's stubs and its
`disable_net_connect!`. A request that has to be visible to them has to stay a plain one, outside a pack.

### Streams in a pack

The streaming verbs are on the pack too, with the same block as on a Session. The block receives the same
`Patron::ResponseStream` once the head has arrived, and runs while the pack is driven: by `join_all`, by `each`,
or by a `join` on any transfer of the pack. Each block runs in a fiber of its own, so several streams are
consumed interleaved, each as fast as its own bytes come, next to the buffered requests of the same pack:

```ruby
multi = sess.multi
meta  = multi.get("/accounts/#{id}")
alice = multi.get_stream("/accounts/1/events") { |s| s.each_line { |line| handle(:alice, line) } }
bob   = multi.get_stream("/accounts/2/events") { |s| s.each_line { |line| handle(:bob, line) } }
multi.join_all

meta.response.body
alice.stats          # => Patron::TransferStats, the receipt, as Session#stream returns it
alice.stats.complete?
```

A streamed transfer is done when its block has returned. Its receipt is `stats` rather than `response`, like
`Session#stream`; reading it before the block has returned raises `Patron::InFlight`. `join` means done for
streams as well: the whole body, not just the head. A failure mid-body raises inside the block, out of the
read that hit it, as it does with `Session#stream`; the transfer is then `failed?` with that error.

An exception the block itself raises fails the transfer. A `Patron::Error` stays with the transfer, to be
re-raised by its `join`; anything else also comes out of the `join`, `join_all` or `each` that was driving the
pack at the time. This is deliberate: the block runs on the joining thread, and `Timeout.timeout` or
`Thread#raise` aimed at the join can land while a block runs, which must not be mistaken for a request
failure. The other transfers are unaffected, and joining again carries on with them. Which join it comes out
of is whichever one happened to be driving, so the `rescue` belongs around the driving call - the `join_all`,
the `each`, or the `join` you expect to be waiting - and not around the verb call that made the transfer.

The fibers the blocks run in are plain, blocking fibers: IO the block does on its own blocks the thread, also
inside Async, rather than yielding to the scheduler. Joining a transfer from inside a block raises
`Patron::Error`: the block is already being driven. A stream left running when the pack is closed is unwound
with `Patron::Aborted`, so its `ensure` clauses run. Bound a stream with `read_timeout` rather than `timeout`,
as with `Session#stream`: the whole-transfer timeout keeps counting while the stream waits for its block.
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

A pack works inside a reactor as well, and is the way to get several requests onto one HTTP/2 connection
from a single task - see [Concurrent HTTP/2 inside an Async reactor](#concurrent-http2-inside-an-async-reactor).

## Concurrent HTTP/2 inside an Async reactor

A reactor offers two different kinds of HTTP concurrency, and they are worth telling apart. Several tasks,
each with its own `Session`, give you several *connections* - that is the shape of the example above, and
towards an HTTP/2 server it opens one connection per task for no particular reason. One task with a pack
gives you several *streams*: the requests of a pack share the Session's connection cache, and an HTTP/2
server multiplexes them onto a single connection, which is what the protocol was built for. The two compose:
tasks for the connections you actually want, a pack inside each for the requests that can share one.

The pack is the half that needs the reactor's cooperation, and it has it. Every wait inside a pack goes
through the Fiber scheduler, so `join` and `join_all` suspend the task and not the thread, and the rest of
the reactor keeps running meanwhile:

```ruby
require "async"

Async do |task|
  session = Patron::Session.new(base_url: "https://api.provider.com", timeout: 10)
  session.warm_up("/health")                   # one connection, handshake already paid for

  pack    = session.multi
  account = pack.get("/accounts/#{id}")        # three streams on that one connection
  orders  = pack.get("/accounts/#{id}/orders")
  limits  = pack.get("/accounts/#{id}/limits")
  pack.join_all                                # suspends this task, not the reactor

  account.response.connection.http_version     # => "HTTP/2"
  account.response.connection.new_connections  # => 0 for all three: nothing new was opened
end
```

`new_connections` is how you check that you are getting what you think you are, and it is worth checking once
per provider rather than assuming. Against an HTTP/2 server every transfer of a warmed-up pack reports `0`.
Against an HTTP/1.1 server the same pack has to open a connection per request in flight instead: three
concurrent requests on a warmed-up Session report `0`, `1`, `0` there, libcurl opening a second connection and
then reusing it. That is still parallel and still worth having, but it is connections rather than
multiplexing, and `multi(max_connections:)` is how you keep it inside what the server tolerates.

Scaling it up means tasks around that shape, with a pool so each task gets a warm Session of its own. The
checkout yields to the reactor like everything else, since `Patron::Pool` is a `Thread::Queue` underneath:

```ruby
SESSIONS = Patron::Pool.new(size: 4) do
  Patron::Session.new(base_url: "https://api.provider.com", timeout: 10,
                      max_connection_age: 3600, tcp_keepalive: 30)
end.warm_up("/health")

Async do |task|
  dashboards = account_ids.map do |id|
    task.async do
      SESSIONS.with do |session|               # yields while waiting for a free member
        pack  = session.multi
        parts = { account: pack.get("/accounts/#{id}"),
                  orders:  pack.get("/accounts/#{id}/orders"),
                  limits:  pack.get("/accounts/#{id}/limits") }
        pack.join_all
        parts.transform_values { |transfer| transfer.response.body }
      end
    end
  end.map(&:wait)
end
```

Four tasks of three requests each is twelve requests over four connections, and it costs about what the
slowest one of them costs. Nothing blocks the reactor on the way: a task ticking every 20 milliseconds
alongside the above keeps ticking throughout.

Cancellation behaves like the rest of the reactor. `task.with_timeout` around a join raises
`Async::TimeoutError` out of it, and `Multi#interrupt` from another task aborts every transfer and raises
`Patron::Aborted` out of the join at once, rather than at the next timeout:

```ruby
Async do |task|
  pack = session.multi
  pack.get("/slow")
  begin
    task.with_timeout(2) { pack.join_all }
  rescue Async::TimeoutError
    pack.close                                 # whatever is still in flight is aborted
  end
  session.get("/fallback")                     # the Session is free again
end
```

`close` is what frees the Session after an interrupted join, so it belongs in an `ensure` - or use the block
form, `session.multi { |pack| ... }`, which joins and closes for you.

Two rules carry into the reactor unchanged, and the reactor is where they are easiest to trip over. One
`Session` per task, as one per thread: a task that reaches for a Session another task has a pack open on gets
`Patron::Error` ("already performing a request in another thread or fiber"). And one driver per pack: a second
task that calls `join`, `join_all` or `each` on a pack whose driver is parked waiting for the network gets
`Patron::Error` ("already being driven by another fiber of this thread"). Fan out over packs, one per task -
not over the transfers of one pack.

### Streams in a pack, in a reactor

The streaming verbs work inside a reactor too, and the interleaving a pack gives their blocks is real. The
fibers Patron runs those blocks in are deliberately *blocking* fibers, though, and in a reactor that
distinction has teeth: anything a stream block waits for on its own account does not reach the scheduler, so
it blocks the reactor thread and every other task with it. A `sleep 0.1` per chunk inside a stream block takes
a reactor task that was ticking twenty times during the transfer down to one tick.

So keep the block to moving bytes, and put the work that waits on a task of its own with a queue in between:

```ruby
Async do |task|
  chunks = Async::Queue.new                    # unbounded: enqueue never waits
  writer = task.async do
    while (chunk = chunks.dequeue)
      slow_consumer.write(chunk)               # IO on a reactor task: suspends properly
    end
  end

  pack = session.multi
  pack.get_stream("/accounts/1/events") { |stream| stream.each { |chunk| chunks.enqueue(chunk) } }
  pack.join_all
  chunks.enqueue(nil)
  writer.wait
end
```

`enqueue` on an unbounded `Async::Queue` is safe from inside the block because it hands the chunk over without
waiting for anything. A reactor primitive that *does* wait is not: an `Async::LimitedQueue` whose consumer has
fallen behind takes the whole reactor down with `No live threads left. Deadlock?`, because the blocking fiber
cannot yield to the scheduler to let that consumer catch up. The same goes for `Async::Semaphore`,
`Async::Condition` and a `sleep` you meant as a reactor sleep.

What the queue costs you is the back-pressure a stream block has by default: a block that does not read holds
its transfer back, and a queue in front of it stops doing that. If you need the back-pressure more than you
need the reactor - a consumer that can fall behind indefinitely, a body too large to buffer the difference -
then consume inside the block and give that stream a thread of its own rather than a task, with its own
Session from the pool.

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

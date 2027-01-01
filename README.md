# asyncchannels

Thread-safe MPMC channels for usage with [chronos](https://github.com/status-im/nim-chronos/)'
`async` event loop, similar to the built-in Nim [`Channel`](https://nim-lang.org/docs/system.html#Channel):

* [Unbounded channel](./asyncchannels/unbounded.nim) - `UnboundedAsyncChannel[TMsg].open()` returns a `(sender, receiver)` handle pair; sends never block
* [Bounded channel](./asyncchannels/bounded.nim) - `BoundedAsyncChannel[TMsg].open(bound)` returns a `(sender, receiver)` handle pair; provides backpressure

The channels are suitable for small to moderately sized messages with relaxed
latency requirements.

See the [source code](./asyncchannels/unbounded.nim) for documentation and more information.

Key implementation details:

- Copies: items are deep-copied by the underlying `Channel` while holding a
  lock. Keep messages small or pass handles to off-channel buffers.
- Memory: Memory usage grows when producers outpace consumers - make sure to
  bound your producers
- Chronos-only wakeups: the channels can wake `chronos`-managed threads/tasks.
  They cannot wake non-`chronos` threads — use plain `Channel` for that direction.
- GC compatibility: the channel works with `arc`, `atomicArc` and `orc`
  (handle reference counting relies on `=destroy`) but your payload may not:
  prefer manually managed memory and off-channel buffers.
- Internals: Wraps a Nim `Channel[T]` and uses `chronos`' `callSoon` to
  wake the consumer event loop.
- Handles may be copied and moved between threads, but each handle instance
  must be used from only one thread at a time (give each thread its own copy).
  Senders may be used on chronos or non-chronos threads; receivers must be
  used on a single chronos event-loop thread. A bounded `send` that parks
  must be awaited on a thread running a chronos dispatcher.

## Getting started

Install `asyncchannels` using `nimble`:

Nimble:
```nim
requires "asyncchannels"
```

`fill_unbounded.nim`:
```nim
import asyncchannels

proc fill(sender: USender[string]) {.thread.} =
  for i in 0 ..< 10:
    sender.send($i)
  sender.close() # signals end of stream

proc main() {.async.} =
  let pair = UnboundedAsyncChannel[string].open()
  var sender = pair.sender
  var receiver = pair.receiver

  var prod: Thread[USender[string]]
  prod.createThread(fill, sender)

  while true:
    let str = await receiver.recv()
    if str.len == 0: # end of stream shows up as default(T)
      break
    echo str

  prod.joinThread()
  receiver.close() # both sides closed - the channel is released automatically

waitFor main()
```

Getting started checklist:

- Small messages / control or handles: Post small structs/ids/handles on the
  channel; store payloads in shared memory (see examples/sharedbuf.nim).
- Sentinel/Opt pattern: Use `Opt[T]` or a sentinel value to signal shutdown.
- Backpressure: Use bounded producers or limit inflight tasks on the producer
  side to avoid unbounded memory growth
- MPSC usage: Prefer a single consumer thread (the Chronos loop that created the
  channel). While multiple consumers work, the common pattern is MPSC with one
  event-loop consumer.
- Fine-grained tasks: For many tiny tasks, prefer taskpools (e.g. nim-taskpools)
  and post only final results to channels.

## Backpressure

A bounded channel - `BoundedAsyncChannel[TMsg].open(bound)` - holds at most `bound` items:
when the bound is hit, `send` parks until a slot is freed.

This makes it a backpressure point - a place where a producer that outpaces its
consumer is forced to wait instead of racing ahead - in networked applications,
this is typically the send buffer while in multithreaded scenarios, it's the
channel.

An `async` program needs **at least one** backpressure point to keep runaway
producers from flooding the system: without one, a fast producer grows its
queue - and the memory behind it - without bound and can starve the rest of
the program of event loop time.

Backpressure is a property of the producer's path through the system, not of
every individual channel: a producer that is throttled somewhere along its path
to the consumer cannot flood the system, no matter how many unbounded channels
sit behind that point.

This is why unbounded channels can safely be used *in between* backpressure
points: an unbounded channel whose producer is itself gated by a bounded channel
(or any other rate-limiting mechanism) cannot accumulate more items than that
gate allows.

Fairness: wakes are scheduled asynchronously (`callSoon`), so waiter order is
only a preference, not a guarantee - a fresh arrival can steal a freed slot or
queued item, and a woken waiter that finds it taken re-parks at the tail of
its list. Under sustained contention a parked sender or receiver can be
repeatedly overtaken; do not rely on strict FIFO delivery.

### Request/response and deadlocks

Two-way communication needs care. If a client sends a request and waits for a
response, the **response should not be posted to a bounded channel**: the
response channel is full precisely because the requester is not draining it -
it is either waiting for this very response or blocked producing further
requests - so when the responder parks on the response `send`, neither side
can make progress: the server waits for the client to drain the channel, the
client waits for the server's response. A deadlock. The response path must
never block, so it should use an unbounded channel.

This does not violate the backpressure rule: in a request/response exchange
each request produces at most one response, so if requests are issued through
a bounded channel, the number of outstanding responses is limited by the
request bound - the unbounded response channel cannot run away. (The argument
assumes a simple request/response exchange; if a single request can trigger
arbitrarily many responses - e.g. a stream - the requesting side needs to not
block reading the responses.)

## Examples

See the [examples](./examples/) folder for ways to structure channel usage for
a variety of use cases such as thread pools and work pipelines involving large
file I/O and computation.

## Chronos and threading

Channels allow posting work between threads using a thread-safe queue along
with a means of discovery for the other thread to know that work has been
posted.

In its most simple form, the discovery mechanism might be based on polling, but
most channels instead use a cross-thread notification mechanism that efficiently
wakes up the target thread if it's sleeping and lets it know that new content is
available.

When using `chronos`, the `chronos` event dispatcher is used to coordinate work
cooperatively between asynchronous tasks on a single thread, with each thread
having its own dispatcher.

The unbounded channel thus uses chronos' native task multiplexing support to
allow tasks to wake up the event dispatcher as items arrive on the channel.

The unbounded channel can be used with different sources:

* native Nim threads, potentially reading tasks from `Channel`
* `chronos` event loop threads
* thread pools such as [`taskpools`](https://github.com/status-im/nim-taskpools/)
* FFI, such as when integrating `chronos` with a foreign scheduler

`asyncchannels` cannot wake non-chronos threads and therefore cannot be
used for posting work to threads that are not managed by `chronos` - when
posting work to such threads, use a channel implementation suitable for that
environment:

* native Nim threads: `Channel`
* Qt GUI: [`signals` and `slots`](https://doc.qt.io/qt-6/threads-qobject.html#signals-and-slots-across-threads)

## Thread safety and garbage collection

Messages (`ref`, `string,`, `seq` and closures) must be deep-copied when
crossing thread boundaries.

This copy may be expensive to perform within the the channel - an alternative
technique is to use unmanaged memory and only pass pointer/size pairs on the
channel, releasing memory manually when the task is finished.

Unamanged memory can be allocated either using the Nim memory manager (
[`createSharedU`](https://nim-lang.org/docs/system.html#createSharedU%2Ctypedesc),
[`deallocShared`](https://nim-lang.org/docs/system.html#deallocShared%2Cpointer))
or the `C` library (`malloc`, `free`).

See see [`sharedbuf`](./examples/utils/sharedbuf.nim) which uses a simple
`malloc`-based allocator.

The `malloc`-based allocator is particular in that it returns memory to the
operating system, unlike `createShared` which recycles it.

## Documentation

Documentation is available in the [implementation](./asyncchannels/unbounded.nim) itself.

## Contributing

Contributions are welcome - if unsure, feel free to post an issue first!

`asyncchannels` follows the [Status Nim Style Guide](https://status-im.github.io/nim-style-guide/)
and the code is formatted using [nph](https://github.com/arnetheduck/nph).

## License

Licensed and distributed under either of

* MIT license: [LICENSE-MIT](LICENSE-MIT) or http://opensource.org/licenses/MIT

or

* Apache License, Version 2.0, ([LICENSE-APACHEv2](LICENSE-APACHEv2) or http://www.apache.org/licenses/LICENSE-2.0)

at your option. These files may not be copied, modified, or distributed except according to those terms.

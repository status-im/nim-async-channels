## Unbounded, thread-safe MPMC channel with independent sender / receiver
## handles.
##
## `UnboundedAsyncChannel[TMsg].open()` returns a `(sender, receiver)` pair. Both handles are thin
## references to a shared implementation object allocated outside the GC.
##
## Thread confinement: a handle may be copied and moved between threads
## (copying retains the channel, moving transfers the instance), but each
## handle *instance* must be used from only one thread at a time - never
## call `send`/`recv`/`close` on the same instance concurrently from two
## threads. Give each thread its own copy (e.g. pass a copy to the thread
## proc) and use that copy only on that thread. Senders may be used on
## chronos or non-chronos threads; receivers must be used on a single
## `chronos` event-loop thread - wakeup notifications are posted to the
## event loop owning the reader.
##
## Fairness: wakes are scheduled with `callSoon`, not delivered
## synchronously, so a fresh `recv` arriving while a wake is in flight
## can steal the queued item, and a woken receiver that finds the item
## taken re-parks at the *tail* of its list. Waiter order is therefore
## only a preference, not a guarantee; under sustained contention a
## parked receiver can be repeatedly overtaken (starved).
##
## `close` on either handle explicitly closes the whole channel (a single
## `closed` flag): no more items will be sent or received, parked receivers
## are woken, and receivers drain the already-queued items before receiving
## `default(TMsg)` (the end-of-stream sentinel). Further `send` calls are
## silently dropped. `close` is idempotent.
##
## Handles are reference-counted: copying a handle retains the channel.
## `release(handle)` drops a handle explicitly - decreasing its side's
## refcount and neutralising the handle - instead of waiting for
## `=destroy` at scope exit (which does not run under `refc`).
## Destroying the last handle of a side does not set `closed`, but the
## `senders` / `receivers` counts reaching zero end that side implicitly:
## parked waiters are woken and observe it (no more items will ever arrive
## from a side whose handles are all gone). The implementation is released
## automatically once the last handle is destroyed and no wake callback is
## in flight - there is no separate `destroy`. After the last handle is
## destroyed neither handle may be used again (the implementation has been
## freed). A receiver can poll `done()` to detect that no more items will
## ever arrive and the queue is drained.
##
## Performance-wise, the channel is suitable for use cases where tasks are:
##
## * relatively large - tens of milliseconds or more to process the data
## * not so numerous - a rate not exceeding the low hundreds per second
## * limited contention per channel (tens of threads, not thousands)
## * limited object sizes - in the hundreds of bytes (actual I/O payloads
##   do not need to go on the channel!)
##
## Although these limitations may seem onerous, they match most real-world
## use cases where disk/process I/O is involved.
##
## When dealing with large payloads, handles to shared memory (or files)
## should be used, rather than posting the payload itself.
##
## If tasks are smaller, `nim-taskpools` provides more granular and efficient
## task scheduling - fine-grained tasks can then be scheduled to taskpools with
## only the final result posted to the channel.
##
## Implementation notes:
##
## In order to keep GC-managed payloads safe across threads, a nim `Channel`
## is used under the hood and the channel inherits its performance profile
## and quirks:
##
## * Items added to the channel are deep-copied inside a lock - this means
##   that the channel is unsuitable for large items or high-contention producers
## * Items received from the channel are similarly copied - this means that
##   at a _minimum_, two copies of the item will be performed - keep the items
##   small!
## * Thread wake-up is done using chronos' `callSoon` mechanism - if
##   the event loop is busy or not working, items will not be cleared from
##   the queue
## * Async operations on the sending side are currently not supported.
## * Given the unbounded nature of the channel itself, the producer must
##   manage backpressure.
##
## Future versions may use a different channel / serialization method and
## thus some of these properties may change (but it certainly can't get worse
## than this!) - in particular, with `ORC` we can reduce the amount of copying
## done and therefore lift several of the restrictions highlighted above.
##
## Waiter storage
## --------------
##
## Parked receivers are held in an intrusive linked list whose nodes are
## allocated with `allocShared0`, i.e. outside the GC. A node is reachable only
## from the channel, which lives on the owner thread: the parking thread's GC
## cannot see it and would sweep it, and the node must also outlive the parking
## thread (Nim frees a thread's GC heap when it exits). A node stores only the
## channel pointer and the future to wake (kept alive with `GC_ref`) - never
## a message; messages live in the std `Channel` storage until received.
##
## Cross-thread wakes
## ------------------
##
## A parked waiter's future is completed on the thread that parked it, not on
## the thread that triggered the wake: chronos coroutines are not thread-safe,
## so a future must only be finished by (or scheduled on) the thread that owns
## it. Each waiter therefore records the dispatcher of the thread it parked on;
## when a wake is triggered from another thread the completion is scheduled on
## the owner's dispatcher via the thread-safe `callSoon`.
##
## Because a wake callback references the implementation, the implementation is
## only released once all handles are gone *and* every scheduled wake callback
## has run. This is tracked by `WaiterList.inflight`: each `callSoon` raises
## it and each wake callback lowers it.

{.push raises: [], gcsafe.}

import std/[atomics, locks], chronos, ./impl

export chronos

# TODO https://github.com/nim-lang/Nim/issues/26071
# proc `=sink`[TMsg](v: var UAsyncChan[TMsg], b: UAsyncChan[TMsg]) {.error.}

type
  UAsyncChan[TMsg] = object
    ## The shared implementation behind a `USender` / `UReceiver` pair.
    lock: Lock

    c: Channel[TMsg]
      # The payload is transported through a standard `Channel`, which
      # deep-copies items into its own (untracked) storage while holding its
      # lock - so a payload cell is never shallow-assigned across threads.
      # TODO Use something more efficient

    count: int ## items currently held in `chan`.
    closed: bool ## Set only by an explicit `close` on either handle.
    freed: bool ## Set when the implementation has been released.
    senders: Atomic[int] ## Number of live sender handles.
    receivers: Atomic[int] ## Number of live receiver handles.
    rwaiters: WaiterList[UWaiter[TMsg]]

  UWaiter[TMsg] = Waiter[ptr UAsyncChan[TMsg]]

  USender*[TMsg] = object
    ## The sending side of an unbounded channel.
    ##
    ## A sender may be copied and moved between threads, but each instance
    ## must be used from only one thread at a time (see the module-level
    ## thread-confinement note). `send` never blocks; the caller is
    ## responsible for managing backpressure. Closing the sender (`close`)
    ## explicitly closes the channel: receivers drain queued items and then
    ## observe the `default(TMsg)` sentinel. Handles are reference-counted -
    ## destroying the last sender ends the sending side.
    d: ptr UAsyncChan[TMsg]

  UReceiver*[TMsg] = object
    ## The receiving side of an unbounded channel.
    ##
    ## A receiver may be copied and moved between threads, but each instance
    ## must be used from only one thread at a time, on a single `chronos`
    ## event-loop thread. `recv` parks (as a future) until an item is
    ## available. Closing the receiver (`close`)
    ## explicitly closes the channel, so further sends are dropped. Handles
    ## are reference-counted - destroying the last receiver ends the receiving
    ## side. `done()` reports whether no more items will ever arrive and the
    ## queue has been drained.
    d: ptr UAsyncChan[TMsg]

  UnboundedAsyncChannel*[TMsg] = object
    ## The `(sender, receiver)` pair returned by `UnboundedAsyncChannel[TMsg].open()`.
    ## TODO https://github.com/nim-lang/Nim/issues/27186
    sender*: USender[TMsg]
    receiver*: UReceiver[TMsg]

proc completeRecvWaiter[TMsg](udata: pointer) {.nimcall.}

proc freeChannel[TMsg](pchan: ptr UAsyncChan[TMsg]) =
  ## Release all shared storage. The caller must not hold the lock.
  pchan.c.close()
  freeWaiters(pchan.rwaiters)
  deinitLock(pchan.lock)
  deallocShared(pchan)

proc closeChannel[TMsg](pchan: ptr UAsyncChan[TMsg]) =
  ## Explicitly close the channel: set `closed` and wake every parked
  ## receiver so it can drain the queue or observe the end of the stream.
  ## Idempotent. The caller must not hold the lock.
  pchan.withChannelLock(chan):
    if chan.closed:
      return
    chan.closed = true
    chan.rwaiters.wakeAll(completeRecvWaiter[TMsg])

func inflight(chan: UAsyncChan): int =
  ## Total wake callbacks in flight
  chan.rwaiters.inflight

proc destroySender[TMsg](pchan: ptr UAsyncChan[TMsg]) =
  ## Release one sender handle. If this was the last sender, wake every
  ## parked receiver so it observes `senders == 0`; then free the
  ## implementation if this was the last handle overall.
  if pchan.senders.decRef():
    let toFree = pchan.withChannelLock(chan):
      chan.rwaiters.wakeAll(completeRecvWaiter[TMsg])
      chan.tryFreeLocked(chan.inflight)
    if toFree:
      freeChannel(pchan)

proc destroyReceiver[TMsg](pchan: ptr UAsyncChan[TMsg]) =
  ## Release one receiver handle. If this was the last receiver, wake every
  ## parked receiver so it observes `receivers == 0`; then free the
  ## implementation if this was the last handle overall.
  if pchan.receivers.decRef():
    let toFree = pchan.withChannelLock(chan):
      chan.rwaiters.wakeAll(completeRecvWaiter[TMsg])
      chan.tryFreeLocked(chan.inflight)

    if toFree:
      freeChannel(pchan)

when defined(nimAllowNonVarDestructor):
  proc `=destroy`*[TMsg](s: USender[TMsg]) =
    if not s.d.isNil:
      destroySender(s.d)

  proc `=destroy`*[TMsg](r: UReceiver[TMsg]) =
    if not r.d.isNil:
      destroyReceiver(r.d)

else:
  proc `=destroy`*[TMsg](s: var USender[TMsg]) =
    if not s.d.isNil:
      destroySender(s.d)

  proc `=destroy`*[TMsg](r: var UReceiver[TMsg]) =
    if not r.d.isNil:
      destroyReceiver(r.d)

proc `=wasMoved`*[TMsg](x: var USender[TMsg]) =
  x.d = nil

proc `=wasMoved`*[TMsg](x: var UReceiver[TMsg]) =
  x.d = nil

proc release*[TMsg](h: var USender[TMsg]) =
  ## Drop this handle: decrease the sender refcount (ending the sending
  ## side if this was the last sender, waking parked waiters) and
  ## neutralise the handle (`h` becomes unusable). Idempotent - releasing
  ## an already-released handle is a no-op. This is `=destroy` plus
  ## `=wasMoved`, done explicitly and immediately, so it also works under
  ## `refc`, where scope exit does not call `=destroy`.
  let pchan = h.d
  h.d = nil
  if not pchan.isNil:
    destroySender(pchan)

proc release*[TMsg](h: var UReceiver[TMsg]) =
  ## Drop this handle: decrease the receiver refcount (ending the
  ## receiving side if this was the last receiver, waking parked
  ## waiters) and neutralise the handle (`h` becomes unusable).
  ## Idempotent - releasing an already-released handle is a no-op. This
  ## is `=destroy` plus `=wasMoved`, done explicitly and immediately,
  ## so it also works under `refc`, where scope exit does not call
  ## `=destroy`.
  let pchan = h.d
  h.d = nil
  if not pchan.isNil:
    destroyReceiver(pchan)

proc `=dup`*[TMsg](src: USender[TMsg]): USender[TMsg] =
  if not src.d.isNil:
    incRef(src.d.senders)
  result.d = src.d

proc `=copy`*[TMsg](dest: var USender[TMsg], src: USender[TMsg]) =
  ## Shares the channel by reference counting.
  if dest.d != src.d: # Self-assignment (or a copy of the same handle)
    if not src.d.isNil:
      src.d.senders.incRef()
    `=destroy`(dest)
    dest.d = src.d

proc `=dup`*[TMsg](src: UReceiver[TMsg]): UReceiver[TMsg] =
  if not src.d.isNil:
    incRef(src.d.receivers)
  result.d = src.d

proc `=copy`*[TMsg](dest: var UReceiver[TMsg], src: UReceiver[TMsg]) =
  ## Shares the channel by reference counting.
  if dest.d != src.d: # Self-assignment (or a copy of the same handle)
    if not src.d.isNil:
      incRef(src.d.receivers)
    `=destroy`(dest)
    dest.d = src.d

proc recvImpl[TMsg](chan: var UAsyncChan[TMsg], fut: Future[TMsg]): bool =
  while chan.count > 0:
    if chan.tryTake(fut):
      return true

  if chan.sendClosed() or chan.recvClosed():
    fut.complete(default(TMsg))
    return true

  false

proc completeRecvWaiter[TMsg](udata: pointer) {.nimcall.} =
  ## Runs on the receiver's owning thread. Serves the receiver (or re-parks
  ## it), then drops this wake's reference on the shared object.
  let
    w = cast[ptr UWaiter[TMsg]](udata)
    pchan = w.v

  var toFree = false
  var reparked = false

  pchan.withChannelLock(chan):
    if w[].cleared():
      # Cancelled while waiting in "callSoon" - the cancelCallback has already
      # released the future; wake up the next waiter if any
      chan.rwaiters.wakeOne(completeRecvWaiter[TMsg])
    else:
      # Keep the lock while we check the queue so that pushing doesn't get
      # interleaved with a concurrent pop that would say "no waiters"
      if not chan.recvImpl(w[].fut(Future[TMsg])):
        # The item was taken by someone else - park again.
        chan.rwaiters.push(w)
        reparked = true

    if chan.rwaiters.inflight.decRefLocked():
      toFree = chan.tryFreeLocked(chan.inflight)

  if not reparked:
    w.free()

  if toFree:
    freeChannel(pchan)

proc open*[TMsg](_: type UnboundedAsyncChannel[TMsg]): UnboundedAsyncChannel[TMsg] =
  ## Create a channel and return its `(sender, receiver)` handle pair.
  ##
  ## The implementation is allocated outside the GC and is released
  ## automatically once the last handle is destroyed and no wake callback is
  ## in flight - no separate `destroy` is needed.
  let pchan = createShared(UAsyncChan[TMsg])
  pchan.c.open(0)

  initLock(pchan.lock)
  pchan.count = 0
  pchan.closed = false
  pchan.freed = false
  pchan.senders.store(1, moRelaxed)
  pchan.receivers.store(1, moRelaxed)

  UnboundedAsyncChannel[TMsg](
    sender: USender[TMsg](d: pchan), receiver: UReceiver[TMsg](d: pchan)
  )

proc send*[TMsg](s: USender[TMsg], msg: sink TMsg) =
  ## Send `msg` on the channel. As the channel is unbounded, this function will
  ## never block.
  ##
  ## The caller is responsible for managing backpressure.
  ##
  ## If the receiver side has been closed (or the sender itself), the message is
  ## silently dropped.
  deepCopyHint(TMsg)

  if s.d.isNil:
    return

  s.d.withChannelLock(chan):
    if chan.recvClosed():
      discard # Drop the message - explicitly closed, or no receivers left.
    else:
      inc chan.count
      chan.c.send(move(msg))

      # A receiver may be parked - wake it on its owning dispatcher
      chan.rwaiters.wakeOne(completeRecvWaiter[TMsg])

proc recv*[TMsg](
    r: UReceiver[TMsg]
): Future[TMsg] {.async: (raises: [CancelledError], raw: true).} =
  ## Receive an item from the channel, waiting until one appears if none are
  ## currently available.
  ##
  ## If the sending side has been closed (or the receiver itself) and no items
  ## remain, a default-initialized item (the end-of-stream sentinel) is
  ## returned.
  ##
  ## Operation may be cancelled.
  deepCopyHint(TMsg)

  let fut = newFuture[TMsg]("UReceiver.recv")
  if r.d.isNil:
    fut.complete(default(TMsg))
  else:
    r.d.withChannelLock(chan):
      if not chan.recvImpl(fut):
        # Empty - park the receiver until an item arrives.

        let w = UWaiter[TMsg].createShared(fut, r.d)

        proc cancellation(udata: pointer) {.gcsafe, raises: [].} =
          # Schedule another waiter, if there is any queued
          w.v.withChannelLock(chan):
            chan.rwaiters.wakeOne(completeRecvWaiter[TMsg])

          w[].clear()

        fut.cancelCallback = cancellation

        chan.rwaiters.push(w)

  fut

proc close*[TMsg](s: USender[TMsg]) =
  ## Explicitly close the channel: no more items will be sent or received.
  ##
  ## Receivers drain the already-queued items and then receive the
  ## `default(TMsg)` sentinel. Any later `send` is silently dropped.
  ## Calling this more than once (on either handle) is a no-op. The
  ## implementation is released automatically once the last handle is
  ## destroyed.
  if not s.d.isNil:
    closeChannel(s.d)

proc close*[TMsg](r: UReceiver[TMsg]) =
  ## Explicitly close the channel: no more items will be sent or received.
  ##
  ## Any later `send` is silently dropped. Pending receivers are completed
  ## with the end-of-stream sentinel. Calling this more than once (on either
  ## handle) is a no-op. The implementation is released automatically once
  ## the last handle is destroyed.
  if not r.d.isNil:
    closeChannel(r.d)

proc closed*[TMsg](s: USender[TMsg]): bool =
  ## `true` once `close` was explicitly called on either handle. Destroying
  ## handles does not set this.
  s.d.isNil or s.d.isClosed()

proc closed*[TMsg](r: UReceiver[TMsg]): bool =
  ## `true` once `close` was explicitly called on either handle. Destroying
  ## handles does not set this.
  r.d.isNil or r.d.isClosed()

proc done*[TMsg](r: UReceiver[TMsg]): bool =
  ## `true` when no more items will ever arrive and the queue has been
  ## drained: every sender handle is gone or the channel was explicitly
  ## closed, and no items remain. A further `recv` will then return the
  ## `default(TMsg)` sentinel instead of parking.
  if r.d.isNil:
    return true
  r.d.withChannelLock(chan):
    result = chan.count == 0 and chan.sendClosed()

{.pop.}

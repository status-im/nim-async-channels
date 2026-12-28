## Bounded, thread-safe MPMC channel with independent sender / receiver
## handles.
##
## `BoundedAsyncChannel[TMsg].open(bound)` returns a `(sender, receiver)` pair
## sharing a channel that holds at most `bound` items. Sending blocks (the
## returned future stays pending) while the channel is full; receiving blocks
## while it is empty. Item transport is delegated to a standard `Channel` so
## GC-managed payloads (`ref`, `string`, `seq`, closures) are deep-copied
## while the channel's lock is held: a payload cell is only ever referenced
## on the thread that produced or consumed it, which keeps the channel safe
## across threads (a shallow assignment of a cell owned by one thread from
## another trips the per-thread collector's assertions).
##
## `close` on either handle explicitly closes the whole channel (a single
## `closed` flag): parked senders and receivers are woken, receivers drain
## the already-queued items and then fail with `ChannelClosedError`, and
## further sends fail. `close` is idempotent.
##
## Thread confinement: a handle may be copied and moved between threads
## (copying retains the channel, moving transfers the instance), but each
## handle *instance* must be used from only one thread at a time - never
## call `send`/`recv`/`close` on the same instance concurrently from two
## threads. Give each thread its own copy (e.g. pass a copy to the thread
## proc) and use that copy only on that thread. A sender that may park
## must be used on a thread running a chronos dispatcher (await the
## returned future, or `waitFor` it); a receiver must be used on a single
## chronos event-loop thread.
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
## The channel works across threads and requires `arc`, `atomicArc` or `orc`
## (handle reference counting relies on `=destroy`).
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
## * Sending is async: `send` returns a `Future[void]` that stays pending
##   while the channel is full, and the future must be awaited (or
##   cancelled) on the dispatching thread that parked it.
##
## Future versions may use a different channel / serialization method and
## thus some of these properties may change (but it certainly can't get worse
## than this!) - in particular, with `ORC` we can reduce the amount of copying
## done and therefore lift several of the restrictions highlighted above.
##
## Waiter storage
## --------------
##
## Parked senders and receivers are held in intrusive linked lists whose
## nodes are allocated with `allocShared0`, i.e. outside the GC. A node is
## reachable only from the channel, which lives on the owner thread: the
## parking thread's GC cannot see it and would sweep it, and the node must
## also outlive the parking thread (Nim frees a thread's GC heap when it
## exits). A node stores only the channel pointer and the future to wake
## (kept alive with `GC_ref`) - never a message. A parked sender's message
## lives in the iterator frame of the non-raw `sendBlocked` async proc on the
## sending thread, i.e. in ordinary GC-managed memory owned by that
## thread, so it stays alive (and uncorrupted) under `refc` while parked.
##
## Fairness
## --------
##
## Wakes are scheduled with `callSoon`, not delivered synchronously, so
## waiter order is only a preference, not a guarantee: a fresh `send` or
## `recv` arriving while a wake is in flight can steal the freed slot or
## queued item, and a woken waiter that finds the slot/item taken
## re-parks at the *tail* of its list. Under sustained contention a
## parked sender or receiver can therefore be repeatedly overtaken
## (starved), even though the common quiescent case wakes waiters in
## arrival order. Do not rely on strict FIFO delivery.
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
##
## A woken sender sends its own item on its own thread and a woken receiver
## receives on its own thread, so payload cells never move across threads.

{.push raises: [], gcsafe.}

import std/[atomics, locks], chronos, results, ./impl

type
  ChannelClosedError* = object of CatchableError
    ## Raised by `send`/`recv` when the channel is closed.

  BAsyncChan[TMsg] = object
    ## The shared implementation behind a `BSender` / `BReceiver` pair.
    lock: Lock

    c: Channel[TMsg]
      # The payload is transported through a standard `Channel`, which
      # deep-copies items into its own (untracked) storage while holding its
      # lock - so a payload cell is never shallow-assigned across threads.
      # TODO Use something more efficient

    capacity: int
    count: int ## items currently held in `chan`.
    closed: bool ## Set only by an explicit `close` on either handle.
    freed: bool ## Set when the implementation has been released.
    senders: Atomic[int] ## Number of live sender handles.
    receivers: Atomic[int] ## Number of live receiver handles.
    rwaiters: WaiterList[BWaiter[TMsg]]
    swaiters: WaiterList[BWaiter[TMsg]]

  BWaiter[TMsg] = Waiter[ptr BAsyncChan[TMsg]]

  BSender*[TMsg] = object
    ## The sending side of a bounded channel.
    ##
    ## A sender may be copied and moved between threads, but each instance
    ## must be used from only one thread at a time (see the module-level
    ## thread-confinement note). `send` blocks (as a future) while the
    ## channel is full; the caller is responsible for managing
    ## backpressure, and a parked `send` must be awaited on a thread
    ## running a chronos dispatcher. Closing the sender (`close`)
    ## explicitly closes the channel: receivers drain queued items and then
    ## fail with `ChannelClosedError`. Handles are reference-counted -
    ## destroying the last sender ends the sending side.
    d: ptr BAsyncChan[TMsg]

  BReceiver*[TMsg] = object
    ## The receiving side of a bounded channel.
    ##
    ## A receiver may be copied and moved between threads, but each instance
    ## must be used from only one thread at a time, on a single `chronos`
    ## event-loop thread. `recv` parks (as a future) until an item is
    ## available. Closing the receiver (`close`) explicitly closes the
    ## channel, so further sends fail with `ChannelClosedError`. Handles
    ## are reference-counted - destroying the last receiver ends the
    ## receiving side. `done()` reports whether no more items will ever
    ## arrive and the queue has been drained.
    d: ptr BAsyncChan[TMsg]

  BoundedAsyncChannel*[TMsg] = object
    ## The `(sender, receiver)` pair returned by `BoundedAsyncChannel[TMsg].open(bound)`.
    ## TODO https://github.com/nim-lang/Nim/issues/27186
    sender*: BSender[TMsg]
    receiver*: BReceiver[TMsg]

proc completeRecvWaiter[TMsg](udata: pointer) {.nimcall.}
proc completeSendWaiter[TMsg](udata: pointer) {.nimcall.}

proc freeChannel[TMsg](pchan: ptr BAsyncChan[TMsg]) =
  ## Release all shared storage. The caller must not hold the lock.
  pchan.c.close()
  freeWaiters(pchan.rwaiters)
  freeWaiters(pchan.swaiters)
  deinitLock(pchan.lock)
  deallocShared(pchan)

proc closeChannel[TMsg](pchan: ptr BAsyncChan[TMsg]) =
  ## Explicitly close the channel: set `closed` and wake every parked waiter
  ## so it can drain the queue or fail with `ChannelClosedError`. Idempotent.
  ## The caller must not hold the lock.
  pchan.withChannelLock(chan):
    if chan.closed:
      return
    chan.closed = true
    chan.rwaiters.wakeAll(completeRecvWaiter[TMsg])
    chan.swaiters.wakeAll(completeSendWaiter[TMsg])

func inflight(chan: BAsyncChan): int =
  ## Total wake callbacks in flight
  chan.rwaiters.inflight + chan.swaiters.inflight

proc destroySender[TMsg](pchan: ptr BAsyncChan[TMsg]) =
  ## Release one sender handle. If this was the last sender, wake every
  ## parked waiter so it observes `senders == 0`; then free the
  ## implementation if this was the last handle overall.
  if decRef(pchan.senders):
    let toFree = pchan.withChannelLock(chan):
      chan.rwaiters.wakeAll(completeRecvWaiter[TMsg])
      chan.swaiters.wakeAll(completeSendWaiter[TMsg])
      chan.tryFreeLocked(chan.inflight)

    if toFree:
      freeChannel(pchan)

proc destroyReceiver[TMsg](pchan: ptr BAsyncChan[TMsg]) =
  ## Release one receiver handle. If this was the last receiver, wake every
  ## parked waiter so it observes `receivers == 0`; then free the
  ## implementation if this was the last handle overall.
  if decRef(pchan.receivers):
    let toFree = pchan.withChannelLock(chan):
      chan.rwaiters.wakeAll(completeRecvWaiter[TMsg])
      chan.swaiters.wakeAll(completeSendWaiter[TMsg])
      chan.tryFreeLocked(chan.inflight)

    if toFree:
      freeChannel(pchan)

when defined(nimAllowNonVarDestructor):
  proc `=destroy`*[TMsg](s: BSender[TMsg]) =
    if not s.d.isNil:
      destroySender(s.d)

  proc `=destroy`*[TMsg](r: BReceiver[TMsg]) =
    if not r.d.isNil:
      destroyReceiver(r.d)

else:
  proc `=destroy`*[TMsg](s: var BSender[TMsg]) =
    if not s.d.isNil:
      destroySender(s.d)

  proc `=destroy`*[TMsg](r: var BReceiver[TMsg]) =
    if not r.d.isNil:
      destroyReceiver(r.d)

proc `=wasMoved`*[TMsg](x: var BSender[TMsg]) =
  x.d = nil

proc `=wasMoved`*[TMsg](x: var BReceiver[TMsg]) =
  x.d = nil

proc `=dup`*[TMsg](src: BSender[TMsg]): BSender[TMsg] =
  if not src.d.isNil:
    incRef(src.d.senders)
  result.d = src.d

proc `=copy`*[TMsg](dest: var BSender[TMsg], src: BSender[TMsg]) =
  if dest.d != src.d: # Self-assignment (or a copy of the same handle)
    if not src.d.isNil:
      src.d.senders.incRef()
    `=destroy`(dest)
    dest.d = src.d

proc `=dup`*[TMsg](src: BReceiver[TMsg]): BReceiver[TMsg] =
  if not src.d.isNil:
    incRef(src.d.receivers)
  result.d = src.d

proc `=copy`*[TMsg](dest: var BReceiver[TMsg], src: BReceiver[TMsg]) =
  if dest.d != src.d: # Self-assignment (or a copy of the same handle)
    if not src.d.isNil:
      incRef(src.d.receivers)
    `=destroy`(dest)
    dest.d = src.d

proc recvImpl[TMsg](chan: var BAsyncChan[TMsg], fut: Future[TMsg]): bool =
  ## Under lock. True if the receiver was served (future completed or failed);
  ## false if it must (re-)park.
  # Drain first: `close` on either handle only ends the stream once the
  # queue is empty.
  if chan.tryTake(fut):
    # A slot freed up - hand it to the oldest parked sender, if any.
    chan.swaiters.wakeOne(completeSendWaiter[TMsg])
    return true
  if chan.sendClosed() or chan.recvClosed():
    fut.fail(new(ChannelClosedError))
    return true
  false

template sendAndNotify(chan: var BAsyncChan, msg: auto) =
  # `send` deep-copies the item into the channel's own storage; the caller
  # keeps its value, so no move is needed here.
  inc chan.count
  chan.c.send(msg)
  chan.rwaiters.wakeOne(completeRecvWaiter[TMsg])

type SendOutcome = enum
  ## Result of `trySend` under the channel lock.
  soAccept ## Item queued; `msg` was moved into the channel.
  soClosed ## No more items will be sent or received.
  soFull ## Channel is full; the sender must park. `msg` is untouched.

proc trySend[TMsg](chan: var BAsyncChan[TMsg], msg: var TMsg): SendOutcome =
  ## Under lock. `msg` is moved out only on the `soAccept` path.
  if chan.sendClosed() or chan.recvClosed():
    soClosed
  elif chan.count < chan.capacity:
    chan.sendAndNotify(move(msg))
    soAccept
  else:
    soFull

proc completeRecvWaiter[TMsg](udata: pointer) {.nimcall.} =
  ## Runs on the receiver's owning thread. Serves the receiver (or re-parks
  ## it), then drops this wake's reference on the shared object.
  let
    w = cast[ptr BWaiter[TMsg]](udata)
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

proc completeSendWaiter[TMsg](udata: pointer) {.nimcall.} =
  ## Runs on the sender's owning thread. Signals the parked `sendBlocked`
  ## async proc to retry - the message lives in its iterator frame, not
  ## in this waiter - then drops this wake's reference on the shared
  ## object. A retry that finds the slot taken re-parks at the tail.
  let
    w = cast[ptr BWaiter[TMsg]](udata)
    pchan = w.v

  var toFree = false

  pchan.withChannelLock(chan):
    if w[].cleared():
      # Cancelled while waiting in "callSoon" - the cancelCallback has already
      # released the future; wake up the next sender if any
      chan.swaiters.wakeOne(completeSendWaiter[TMsg])
    else:
      w[].fut(Future[void]).complete()

    if chan.swaiters.inflight.decRefLocked():
      toFree = chan.tryFreeLocked(chan.inflight)

  w.free()

  if toFree:
    freeChannel(pchan)

proc release*[TMsg](h: var BSender[TMsg]) =
  ## Drop this handle: when all sender handles are released, the channel is
  ## closed for sending.
  ##
  ## Handles do not need to be released explicitly, but `release` is provided
  ## for use under `refc`, where scope exit does not call `=destroy` immediately.
  let pchan = h.d
  h.d = nil
  if not pchan.isNil:
    destroySender(pchan)

proc release*[TMsg](h: var BReceiver[TMsg]) =
  ## Drop this handle: when all receiver handles are released, the channel is
  ## closed for receiving and messages will be discarded.
  ##
  ## Handles do not need to be released explicitly, but `release` is provided
  ## for use under `refc`, where scope exit does not call `=destroy` immediately.
  let pchan = h.d
  h.d = nil
  if not pchan.isNil:
    destroyReceiver(pchan)

proc open*[TMsg](
    _: type BoundedAsyncChannel[TMsg], bound: int
): BoundedAsyncChannel[TMsg] =
  ## Create a bounded channel holding at most `bound` items and return its
  ## `(sender, receiver)` handle pair.
  ##
  ## Bound must be greater than 0 (bound 1 is valid). Violating this is
  ## an assertion failure (`doAssert`), not a catchable exception.
  ## TODO support bound 0 for rendezvous channels
  ##
  ## The implementation is allocated outside the GC and is released
  ## automatically once the last handle is destroyed and no wake callback is
  ## in flight - no separate `destroy` is needed. `bound` must be positive.
  doAssert bound > 0, "bound must be positive"
  let pchan = createShared(BAsyncChan[TMsg])
  pchan.capacity = bound
  pchan.c.open(0)

  initLock(pchan.lock)
  pchan.count = 0
  pchan.closed = false
  pchan.freed = false
  pchan.senders.store(1, moRelaxed)
  pchan.receivers.store(1, moRelaxed)

  BoundedAsyncChannel[TMsg](
    sender: BSender[TMsg](d: pchan), receiver: BReceiver[TMsg](d: pchan)
  )

proc sendBlocked[TMsg](
    s: BSender[TMsg], initMsg: TMsg
) {.async: (raises: [ChannelClosedError, CancelledError]).} =
  ## Slow/blocked path for `send`, entered only when the channel is full.
  ## `msg` (and the sender handle copy) live in this proc's iterator frame on
  ## the sending thread.
  ## When a slot frees up, `completeSendWaiter` signals that future and this
  ## proc retries under the lock, re-parking at the tail if the slot was stolen.
  ## Cancelling the returned future cancels the awaited wake future,
  ## which marks the waiter cleared and wakes the next sender; the
  ## iterator frame (and `msg`) is then released by the GC.
  var msg = initMsg
  while true:
    if s.d.isNil:
      raise newException(ChannelClosedError, "channel is closed")

    let wake = newInternalRaisesFuture[void, (CancelledError,)]("BSender.send.wait")
    var outcome: SendOutcome
    s.d.withChannelLock(chan):
      outcome = chan.trySend(msg)
      if outcome == soFull:
        let w = BWaiter[TMsg].createShared(wake, s.d)

        proc cancellation(udata: pointer) {.gcsafe, raises: [].} =
          # Schedule another waiter, if there is any queued
          w.v.withChannelLock(chan):
            chan.swaiters.wakeOne(completeSendWaiter[TMsg])

          w[].clear()

        wake.cancelCallback = cancellation
        chan.swaiters.push(w)

    if outcome == soAccept:
      return
    if outcome == soClosed:
      raise newException(ChannelClosedError, "channel is closed")
    await wake

proc send*[TMsg](
    s: BSender[TMsg], msg: sink TMsg
): Future[void] {.async: (raises: [ChannelClosedError, CancelledError], raw: true).} =
  ## Send `msg` on the channel.
  ##
  ## The returned future stays pending while the channel is full; it fails with
  ## `ChannelClosedError` if the channel is closed or no receivers remain.
  ## The fast path is synchronous; only a full channel falls through to the
  ## async `sendBlocked` path, whose iterator frame holds `msg` while parked.
  deepCopyHint(TMsg)

  if s.d.isNil:
    let fut = newFuture[void]("BSender.send")
    fut.fail(new(ChannelClosedError))
    return fut

  case s.d.withChannelLock(chan, chan.trySend(msg))
  of soAccept:
    let fut = newFuture[void]("BSender.send")
    fut.complete()
    return fut
  of soClosed:
    let fut = newFuture[void]("BSender.send")
    fut.fail(new(ChannelClosedError))
    return fut
  of soFull:
    return sendBlocked(s, move(msg))

proc recv*[TMsg](
    r: BReceiver[TMsg]
): Future[TMsg] {.async: (raises: [ChannelClosedError, CancelledError], raw: true).} =
  ## Receive an item from the channel, waiting until one appears if none are
  ## currently available.
  ##
  ## The returned future stays pending while the channel is empty; it fails
  ## with `ChannelClosedError` once the channel is closed and drained.
  ##
  ## Operation may be cancelled.
  deepCopyHint(TMsg)

  let fut = newFuture[TMsg]("BReceiver.recv")
  if r.d.isNil:
    fut.fail(new(ChannelClosedError))
  else:
    r.d.withChannelLock(chan):
      if not chan.recvImpl(fut):
        # Empty - park the receiver until an item arrives.
        let w = BWaiter[TMsg].createShared(fut, r.d)

        proc cancellation(udata: pointer) {.gcsafe, raises: [].} =
          # Schedule another waiter, if there is any queued
          w.v.withChannelLock(chan):
            chan.rwaiters.wakeOne(completeRecvWaiter[TMsg])

          # We clear the waiter here to let the gc claim the future in it - the
          # rest will be freed when traversing the linked list
          w[].clear()

        fut.cancelCallback = cancellation

        chan.rwaiters.push(w)

  fut

proc close*[TMsg](s: BSender[TMsg]) =
  ## Explicitly close the channel: no more items will be sent or received.
  ##
  ## There is no need to excplicitly close the channel - it closes by itself
  ## once all handles of either side are destroyed - see `release`.
  ##
  ## Receivers drain the already-queued items and then fail with
  ## `ChannelClosedError`; parked senders are failed. Calling this more than
  ## once (on either handle) is a no-op.
  if not s.d.isNil:
    closeChannel(s.d)

proc close*[TMsg](r: BReceiver[TMsg]) =
  ## Explicitly close the channel: no more items will be sent or received.
  ##
  ## There is no need to excplicitly close the channel - it closes by itself
  ## once all handles of either side are destroyed - see `release`.
  ##
  ## Receivers drain the already-queued items and then fail with
  ## `ChannelClosedError`; parked senders are failed. Calling this more than
  ## once (on either handle) is a no-op.
  if not r.d.isNil:
    closeChannel(r.d)

func closed*[TMsg](s: BSender[TMsg]): bool =
  ## `true` once `close` was explicitly called on either handle or this handle
  ## was released.
  s.d.isClosed()

func closed*[TMsg](r: BReceiver[TMsg]): bool =
  ## `true` once `close` was explicitly called on either handle or this handle
  ## was released.
  r.d.isClosed()

func done*[TMsg](r: BReceiver[TMsg]): bool =
  ## `true` when sending is closed (all sender handles have been released) and
  ## the queue is drained (or the handle has been released)
  r.d.isNil or r.d.withChannelLock(chan, chan.count == 0 and chan.sendClosed())

{.pop.}

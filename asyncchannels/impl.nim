## Private shared implementation details for both bounded and unbounded channels
##
## The two channels have their own waiter and channel-object types, but the
## algorithms that manage them are identical: FIFO waiter lists, wake
## scheduling via `callSoon`, in-flight wake bookkeeping, and the release of
## shared storage once all handles are gone.

{.push raises: [], gcsafe.}

import std/[atomics, locks, typetraits], chronos

const asyncchannelsHints {.booldefine.} = true

type Waiter*[T] = object
  ## A receiver that arrived when there were no items in the queue.
  ##
  ## Waiters get notified via `callSoon` when an item arrives - when there are
  ## multiple dispatchers (ie multiple event loops/threads), work may be
  ## stolen by another thread while the waiter is waking up.
  ##
  ## Stopping the dispatcher without cancelling its waiter causes undefined
  ## behavior for the queue.
  next: ptr Waiter[T]
  disp: DispatcherHandle
  pfut: pointer ## `Future[TMsg]`, kept alive with `GC_ref`.
  v: T

proc createShared*[T](W: type Waiter[T], fut: FutureBase, v: sink T): ptr W =
  var res = createShared(W)

  # Waiter does not get traced so we must ensure the future does not get
  # collected manually
  GC_ref(fut)

  res[] = W(
    next: nil,
    disp: getThreadDispatcher().handle(),
    pfut: cast[pointer](fut),
    v: move(v),
  )

  res

func clear*(w: var Waiter) =
  # clear must only be called from the thread in which the future was allocated
  if not w.pfut.isNil:
    let fut = cast[FutureBase](move(w.pfut))
    GC_unref(fut)

func cleared*(w: Waiter): bool =
  w.pfut.isNil

func fut*(w: Waiter, F: type FutureBase): F =
  cast[F](w.pfut)

proc free*(w: ptr Waiter) =
  w[].clear()

  freeShared(w)

template withChannelLock*[T](v: ptr T, chan, body: untyped): untyped =
  block:
    acquire v[].lock
    defer:
      release v[].lock
    template chan(): T {.inject.} =
      v[]

    body

proc deepCopyHint*(TMsg: typedesc) =
  when asyncchannelsHints and (not defined(gcDestructors)) and
      (not supportsCopyMem(TMsg) or sizeof(TMsg) > 64):
    when (NimMajor, NimMinor) >= (2, 2):
      {.
        hint: $TMsg & " deep-copied - references are not preserved and copy may be slow"
      .}

proc tryFreeLocked*[T](tc: var T, inflight: int): bool =
  ## True when the channel implementation can be released: no live sender or
  ## receiver handles and no wake callback in flight. The caller must hold
  ## the lock. `inflight` is the total number of wake callbacks scheduled but
  ## not yet run, summed over the channel's `WaiterList`s (see their
  ## `inflight` fields). Whether the channel was explicitly closed is
  ## irrelevant here: with no handles left, nothing can touch it again.
  if not tc.freed and inflight == 0 and tc.senders.load(moRelaxed) == 0 and
      tc.receivers.load(moRelaxed) == 0:
    tc.freed = true
    true
  else:
    false

proc incRef*(v: var Atomic[int]) =
  ## Increment a reference count (e.g. `senders`, `receivers`).
  discard v.fetchAdd(1, moRelaxed)

proc decRef*(v: var Atomic[int]): bool =
  ## Decrement a reference count. True when this took the count from 1 to 0,
  ## i.e. this was the last handle of that side (or the last handle overall).
  v.fetchSub(1, moAcquireRelease) == 1

proc incRefLocked*(v: var int) =
  ## Increment a reference count inside the lock.
  v += 1

proc decRefLocked*(v: var int): bool =
  ## Decrement a reference count inside the lock.
  v -= 1
  v == 0

type WaiterList*[T] = object
  ## Intrusive FIFO list of waiter nodes allocated outside the GC. `T` must
  ## have a `next: ptr T` field, which the list uses to link its nodes.
  ##
  ## `inflight` counts the wake callbacks (`callSoon`) scheduled from this
  ## list but not yet run. A wake callback references the channel, so the
  ## channel may only be released once every list's `inflight` is back to
  ## zero (see `tryFreeLocked`).
  head*: ptr T
  tail*: ptr T
  inflight*: int ## Wake callbacks scheduled but not yet run.

proc push*[T](list: var WaiterList[T], w: ptr T) =
  ## Append `w` to the tail of `list`. The caller must hold the channel lock.
  w.next = nil
  if list.tail != nil:
    list.tail.next = w
  else:
    list.head = w
  list.tail = w

proc pop*[T](list: var WaiterList[T]): ptr T =
  ## Remove and return the head (oldest) node from `list`, or nil if the
  ## list is empty. The caller must hold the channel lock.
  result = list.head
  if result != nil:
    list.head = result.next
    if list.head == nil:
      list.tail = nil
    result.next = nil

proc popWaiter*[T](list: var WaiterList[T]): ptr T =
  ## Like `pop`, but skips cancelled waiters: nodes whose `fut` is nil are
  ## unlinked and deallocated, until a live waiter (or the end of the list)
  ## is reached. The caller must hold the channel lock.
  while true:
    let w = list.pop()
    if w == nil or w.pfut != nil:
      return w

    # Cancelled waiter - skip and dealloc
    deallocShared(w)

func empty*[T](list: WaiterList[T]): bool =
  list.head.isNil

proc wakeOne*[T](
    waiters: var WaiterList[T],
    complete: proc(udata: pointer) {.nimcall, gcsafe, raises: [].},
) =
  ## Pop the oldest live waiter and schedule its completion on its owning
  ## dispatcher via `complete`. The caller must hold the channel lock:
  ## raising `waiters.inflight` and the `callSoon` are done together so
  ## that the wake bookkeeping stays consistent.
  let w = waiters.popWaiter()

  if not w.isNil:
    waiters.inflight.inc
    w.disp.callSoon(complete, w)

proc wakeAll*[T](
    waiters: var WaiterList[T],
    complete: proc(udata: pointer) {.nimcall, gcsafe, raises: [].},
) =
  ## Wake every parked waiter. The caller holds the lock; each wake is
  ## scheduled on the waiter's owning dispatcher and raises
  ## `waiters.inflight`.
  while not waiters.empty():
    waiters.wakeOne(complete)

proc tryTake*[TChannel, TMsg](chan: var TChannel, fut: Future[TMsg]): bool =
  ## Under lock, try to take one queued item into `fut`. True if an item was
  ## taken (and `fut` completed); false if the queue was empty or `tryRecv`
  ## failed under contention.
  if chan.count > 0:
    var (dataAvailable, msg) = chan.c.tryRecv()
    if dataAvailable:
      dec chan.count
      fut.complete(move(msg))
      return true
  false

proc freeWaiters*[TWaiter](list: var WaiterList[TWaiter]) =
  ## We can free the waiters but their futures and referenced items will stay
  ## allocated / leak
  ## TODO consider a strict mode where this is detected
  var w = list.head
  while w != nil:
    let nxt = w.next
    # `free` is not safe here since we're getting called from a "random" thread
    freeShared(w)
    w = nxt
  list.head = nil
  list.tail = nil

proc sendClosed*[T](chan: var T): bool =
  ## Under lock: `true` when no more items will ever be sent - the channel
  ## was explicitly closed, or every sender handle is gone
  ## (`senders == 0`).
  chan.closed or chan.senders.load(moRelaxed) == 0

proc recvClosed*[T](chan: var T): bool =
  ## Under lock: `true` when no more items will ever be received - the
  ## channel was explicitly closed, or every receiver handle is gone
  ## (`receivers == 0`).
  chan.closed or chan.receivers.load(moRelaxed) == 0

proc isClosed*[T](chan: ptr T): bool =
  ## `true` once `close` was explicitly called on either handle.
  chan.isNil or chan.withChannelLock(chan, chan.closed)

{.pop.}

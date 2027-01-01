{.used.}
import chronos, chronos/unittest2/asynctests, ../asyncchannels/bounded

proc finish[T](sender: BSender[T], receiver: BReceiver[T]) {.async.} =
  sender.close()
  receiver.close()
  # Let the event loop run the wake callbacks scheduled by the closes so that
  # any parked waiters are removed and the storage is released.
  await sleepAsync(1.milliseconds)

suite "BoundedChannel":
  asyncTest "basic send and recv":
    let pair = BoundedAsyncChannel[int].open(4)
    var sender = pair.sender
    var receiver = pair.receiver
    await sender.send(42)
    check (await receiver.recv()) == 42
    await finish(sender, receiver)

  asyncTest "send blocks when the channel is full":
    let pair = BoundedAsyncChannel[int].open(1)
    var sender = pair.sender
    var receiver = pair.receiver
    await sender.send(1)
    let f2 = sender.send(2)
    check f2.finished() == false
    check (await receiver.recv()) == 1
    await f2
    check (await receiver.recv()) == 2
    await finish(sender, receiver)

  asyncTest "blocked senders are woken in order":
    let pair = BoundedAsyncChannel[int].open(1)
    var sender = pair.sender
    var receiver = pair.receiver
    await sender.send(0)
    let
      f1 = sender.send(1)
      f2 = sender.send(2)
      f3 = sender.send(3)
    check f1.finished() == false
    check f2.finished() == false
    check f3.finished() == false
    check (await receiver.recv()) == 0
    await f1
    check (await receiver.recv()) == 1
    await f2
    check (await receiver.recv()) == 2
    await f3
    check (await receiver.recv()) == 3
    await finish(sender, receiver)

  asyncTest "closeSend drains queued items then fails receivers":
    let pair = BoundedAsyncChannel[int].open(4)
    var sender = pair.sender
    var receiver = pair.receiver
    await sender.send(1)
    await sender.send(2)
    sender.close()
    check (await receiver.recv()) == 1
    check (await receiver.recv()) == 2
    expect ChannelClosedError:
      discard await receiver.recv()
    receiver.close()

  asyncTest "closeSend fails pending receivers":
    let pair = BoundedAsyncChannel[int].open(4)
    var sender = pair.sender
    var receiver = pair.receiver
    # No items sent - the channel is empty, so recv parks.
    let r1 = receiver.recv()
    check not r1.finished()
    sender.close()
    expect ChannelClosedError:
      discard await r1
    receiver.close()

  asyncTest "send after closeSend fails":
    let pair = BoundedAsyncChannel[int].open(1)
    var sender = pair.sender
    var receiver = pair.receiver
    sender.close()
    expect ChannelClosedError:
      await sender.send(1)
    receiver.close()

  asyncTest "closeRecv drains queued items and fails senders":
    let pair = BoundedAsyncChannel[int].open(4)
    var sender = pair.sender
    var receiver = pair.receiver
    await sender.send(1)
    await sender.send(2)
    receiver.close()
    expect ChannelClosedError:
      await sender.send(3)
    check (await receiver.recv()) == 1
    check (await receiver.recv()) == 2
    expect ChannelClosedError:
      discard await receiver.recv()
    sender.close()

  asyncTest "closeRecv fails parked receivers":
    let pair = BoundedAsyncChannel[int].open(1)
    var sender = pair.sender
    var receiver = pair.receiver
    let r = receiver.recv()
    check r.finished() == false
    receiver.close()
    expect ChannelClosedError:
      discard await r
    sender.close()

  asyncTest "closeRecv fails parked senders":
    let pair = BoundedAsyncChannel[int].open(1)
    var sender = pair.sender
    var receiver = pair.receiver
    await sender.send(1)
    let f2 = sender.send(2) # parked: the channel is full
    check f2.finished() == false
    receiver.close()
    expect ChannelClosedError:
      await f2
    sender.close()

  asyncTest "closes are idempotent":
    let pair = BoundedAsyncChannel[int].open(1)
    var sender = pair.sender
    var receiver = pair.receiver
    sender.close()
    sender.close()
    # Closing the receiver releases the storage once both sides are closed -
    # the handles must not be used again afterwards.
    receiver.close()

  asyncTest "cancelling a blocked sender":
    let pair = BoundedAsyncChannel[int].open(1)
    var sender = pair.sender
    var receiver = pair.receiver
    await sender.send(1)
    let f2 = sender.send(2)
    check f2.finished() == false
    await f2.cancelAndWait()
    # The queued item is still there and the channel keeps working.
    check (await receiver.recv()) == 1
    let f3 = sender.send(3)
    await f3
    check (await receiver.recv()) == 3
    await finish(sender, receiver)

  asyncTest "cancelling a blocked receiver":
    let pair = BoundedAsyncChannel[int].open(1)
    var sender = pair.sender
    var receiver = pair.receiver
    let r = receiver.recv()
    check r.finished() == false
    await r.cancelAndWait()
    await sender.send(1)
    check (await receiver.recv()) == 1
    await finish(sender, receiver)

  asyncTest "send from another thread blocks and is woken":
    let pair = BoundedAsyncChannel[string].open(1)
    var sender = pair.sender
    var receiver = pair.receiver
    await sender.send("full")

    let done = createShared(bool)
    proc sendFromThread(args: (BSender[string], ptr bool)) {.thread, nimcall.} =
      let
        s = args[0]
        done = args[1]
      # The channel completes this future on *this* thread (the wake is
      # scheduled on this thread's dispatcher), so `waitFor` - which polls
      # that dispatcher - is the correct way to block here.
      let f = s.send("hello")
      waitFor f
      done[] = true

    var t: Thread[(BSender[string], ptr bool)]
    createThread(t, sendFromThread, (sender, done))
    # Give the sender time to park on the full channel; it must still be
    # blocked since no slot has been freed.
    await sleepAsync(50.milliseconds)
    check not done[]
    # Receiving frees the slot and wakes the sender (completing its
    # future from this thread).
    check (await receiver.recv()) == "full"
    while not done[]:
      await sleepAsync(1.milliseconds)
    check (await receiver.recv()) == "hello"
    joinThread(t)
    await finish(sender, receiver)

  asyncTest "destroying senders closes only when the last one goes":
    var sender: BSender[int]
    var receiver: BReceiver[int]
    block:
      let pair = BoundedAsyncChannel[int].open(4)
      sender = pair.sender
      receiver = pair.receiver

    await sender.send(42)
    var copy = sender # second live sender handle
    await copy.send(100)

    # Destroying the original sender copy must not close the sending side:
    # `copy` is still live.
    sender = default(BSender[int])
    check:
      not copy.closed()
    await copy.send(7)

    # Destroying the last sender closes the sending side: receivers drain
    # the queued items, then fail with ChannelClosedError.
    copy = default(BSender[int])
    GC_fullCollect() # release any heap-held handle copies
    check (await receiver.recv()) == 42
    check (await receiver.recv()) == 100
    check (await receiver.recv()) == 7
    expect ChannelClosedError:
      discard await receiver.recv()

    receiver.close()

  asyncTest "destroying the last receiver fails parked senders":
    var sender: BSender[int]
    var receiver: BReceiver[int]
    block:
      let pair = BoundedAsyncChannel[int].open(1)
      sender = pair.sender
      receiver = pair.receiver

    await sender.send(1)
    let f = sender.send(2) # parked: the channel is full
    check not f.finished()

    receiver = default(BReceiver[int])
    GC_fullCollect() # release any heap-held handle copies
    expect ChannelClosedError:
      await f

    sender.close()

  asyncTest "cancelling the first of two parked senders wakes the next sender":
    var sender: BSender[int]
    var receiver: BReceiver[int]
    block:
      let pair = BoundedAsyncChannel[int].open(1)
      sender = pair.sender
      receiver = pair.receiver

    await sender.send(1) # fills the channel
    let f1 = sender.send(2) # parked
    let f2 = sender.send(3) # parked behind f1
    check not f1.finished() and not f2.finished()

    await f1.cancelAndWait()
    check f1.cancelled()

    # Freeing a slot must wake f2, not the cancelled f1.
    check (await receiver.recv()) == 1
    await f2
    check (await receiver.recv()) == 3
    await finish(sender, receiver)

  asyncTest "cancelling the first of two parked receivers wakes the next receiver":
    var sender: BSender[int]
    var receiver: BReceiver[int]
    block:
      let pair = BoundedAsyncChannel[int].open(1)
      sender = pair.sender
      receiver = pair.receiver

    let r1 = receiver.recv() # parked
    let r2 = receiver.recv() # parked behind r1
    check not r1.finished() and not r2.finished()

    await r1.cancelAndWait()
    check r1.cancelled()

    # The item must go to r2, not the cancelled r1.
    await sender.send(42)
    check (await r2) == 42
    await finish(sender, receiver)

  asyncTest "cancelling an in-flight receiver hands the item to the next receiver":
    var sender: BSender[int]
    var receiver: BReceiver[int]
    block:
      let pair = BoundedAsyncChannel[int].open(1)
      sender = pair.sender
      receiver = pair.receiver

    let r1 = receiver.recv() # parked
    let r2 = receiver.recv() # parked behind r1

    # Wakes r1 (scheduled, not yet run) - then cancel it before the loop runs.
    await sender.send(42)
    await r1.cancelAndWait()
    check r1.cancelled()

    # The in-flight wake must not lose the item: r2 receives it.
    check (await r2) == 42
    await finish(sender, receiver)

  asyncTest "cancelling an in-flight sender hands the slot to the next sender":
    var sender: BSender[int]
    var receiver: BReceiver[int]
    block:
      let pair = BoundedAsyncChannel[int].open(1)
      sender = pair.sender
      receiver = pair.receiver

    await sender.send(1) # fills the channel
    let f1 = sender.send(2) # parked
    let f2 = sender.send(3) # parked behind f1

    # Freeing a slot wakes f1 (scheduled, not yet run) - then cancel it.
    check (await receiver.recv()) == 1
    await f1.cancelAndWait()
    check f1.cancelled()

    # The freed slot must go to f2.
    await f2
    check (await receiver.recv()) == 3
    await finish(sender, receiver)

  asyncTest "self-assignment is a no-op":
    var sender: BSender[int]
    var receiver: BReceiver[int]
    block:
      let pair = BoundedAsyncChannel[int].open(1)
      sender = pair.sender
      receiver = pair.receiver

    sender = sender
    receiver = receiver

    check:
      not sender.closed()
      not receiver.closed()
    await sender.send(42)
    check (await receiver.recv()) == 42
    await finish(sender, receiver)

  asyncTest "release drops a handle and is idempotent":
    var sender: BSender[int]
    var receiver: BReceiver[int]
    block:
      let pair = BoundedAsyncChannel[int].open(4)
      sender = pair.sender
      receiver = pair.receiver

    await sender.send(42)
    var copy = sender # second live sender handle
    sender.release()
    check sender.closed() # released handle is neutralised
    check not copy.closed() # the other copy keeps the sending side alive
    await copy.send(7)

    copy.release()
    copy.release() # idempotent: releasing again is a no-op
    check (await receiver.recv()) == 42
    check (await receiver.recv()) == 7
    expect ChannelClosedError: # last sender released: drained, then fails
      discard await receiver.recv()

    receiver.release()
    receiver.release()
    check receiver.closed()
    check receiver.done()

  asyncTest "release on a default handle is a no-op":
    var sender: BSender[int]
    var receiver: BReceiver[int]
    sender.release()
    receiver.release()
    check sender.closed()
    check receiver.closed()

  asyncTest "done() tracks senders gone and drained queue":
    var sender: BSender[int]
    var receiver: BReceiver[int]
    block:
      let pair = BoundedAsyncChannel[int].open(4)
      sender = pair.sender
      receiver = pair.receiver

    check not receiver.done() # Sender still live
    await sender.send(42)
    check not receiver.done() # Item queued

    # Destroying the last sender ends sending, but does not set `closed`.
    sender = default(BSender[int])
    GC_fullCollect() # release any heap-held handle copies
    check not receiver.closed()
    check not receiver.done() # Still one queued item
    check (await receiver.recv()) == 42
    check receiver.done() # All senders gone and drained
    expect ChannelClosedError:
      discard await receiver.recv()
    receiver.close()

  asyncTest "parked sender message survives GC churn (refc regression)":
    # The parked message must live in the sendSlow iterator frame (GC
    # memory on the sending thread), not in the untraced shared-memory
    # waiter node - under refc, churning the GC while parked must not
    # collect or corrupt it.
    let pair = BoundedAsyncChannel[string].open(1)
    var sender = pair.sender
    var receiver = pair.receiver
    await sender.send("first")
    let f = sender.send("second-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx")
    check not f.finished()
    for i in 0 ..< 2000:
      var s = "churn-" & $i & "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
      discard s.len
      GC_fullCollect()
    check (await receiver.recv()) == "first"
    await f
    check (await receiver.recv()) == "second-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
    await finish(sender, receiver)

  asyncTest "done() after close":
    let pair = BoundedAsyncChannel[int].open(4)
    var sender = pair.sender
    var receiver = pair.receiver

    await sender.send(1)
    sender.close()
    # `close` sets a single flag: closing the sender closes it for the
    # receiver too, but the queued item must drain first.
    check receiver.closed()
    check not receiver.done()
    check (await receiver.recv()) == 1
    check receiver.done()
    expect ChannelClosedError:
      discard await receiver.recv()
    receiver.close()

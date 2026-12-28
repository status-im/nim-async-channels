{.used.}
import std/atomics, ../asyncchannels, unittest2

suite "UnboundedChannel":
  test "Same thread, int":
    let pair = UnboundedAsyncChannel[int].open()
    var sender = pair.sender
    var receiver = pair.receiver

    for i in 0 ..< 10:
      sender.send(i)

    for i in 0 ..< 10:
      check:
        i == waitFor(receiver.recv())

    sender.close()
    receiver.close()

  test "Same thread, string":
    let pair = UnboundedAsyncChannel[string].open()
    var sender = pair.sender
    var receiver = pair.receiver

    for i in 0 ..< 10:
      sender.send($i)

    for i in 0 ..< 10:
      check:
        $i == waitFor(receiver.recv())

    sender.close()
    receiver.close()

  test "SPSC, string":
    let pair = UnboundedAsyncChannel[string].open()
    var sender = pair.sender
    var receiver = pair.receiver

    proc fill(s: USender[string]) {.thread, gcsafe, nimcall.} =
      for i in 0 ..< 10:
        s.send($i)

    var prod: Thread[USender[string]]
    prod.createThread(fill, sender)

    for i in 0 ..< 10:
      check:
        $i == waitFor(receiver.recv())

    prod.joinThread()
    sender.close()
    receiver.close()

  test "MPMC, string":
    let pair = UnboundedAsyncChannel[int].open()
    var sender = pair.sender
    var receiver = pair.receiver

    var producers = newSeq[Thread[(USender[int], Moment, ptr Atomic[int])]](100)
    var consumers = newSeq[Thread[(UReceiver[int], ptr Atomic[int])]](100)

    let start = Moment.now()

    var sump, sumc: Atomic[int]
    proc prod(p: (USender[int], Moment, ptr Atomic[int])) {.thread, gcsafe, nimcall.} =
      var i = 0
      while Moment.now() < (p[1] + 500.millis):
        i += 1
        p[2][].atomicInc(i)
        p[0].send(i)

      p[0].send(0)

    proc cons(p: (UReceiver[int], ptr Atomic[int])) {.thread, gcsafe, nimcall.} =
      while true:
        let i = waitFor p[0].recv()
        if i == 0:
          return
        p[1][].atomicInc(i)

    for p in producers.mitems():
      createThread(p, prod, (sender, start, addr sump))

    for p in consumers.mitems():
      createThread(p, cons, (receiver, addr sumc))

    for p in producers.mitems():
      p.joinThread()

    for p in consumers.mitems():
      p.joinThread()

    check:
      sump == sumc

    sender.close()
    receiver.close()

  test "close after send delivers both item and close signal":
    let pair = UnboundedAsyncChannel[int].open()
    var sender = pair.sender
    var receiver = pair.receiver

    sender.send(42)
    sender.send(100)
    sender.close()

    check:
      waitFor(receiver.recv()) == 42
    check:
      waitFor(receiver.recv()) == 100
    # After close, recv should return default
    check:
      waitFor(receiver.recv()) == 0

    receiver.close()

  test "cancellation before queueing (item already available)":
    let pair = UnboundedAsyncChannel[int].open()
    var sender = pair.sender
    var receiver = pair.receiver

    sender.send(99)

    var fut = receiver.recv()
    # recv returns immediately (no waiter queued) - cancel is noop
    waitFor fut.cancelAndWait()
    check:
      waitFor(fut) == 99

    sender.close()
    receiver.close()

  test "cancellation after queueing before send":
    let pair = UnboundedAsyncChannel[int].open()
    var sender = pair.sender
    var receiver = pair.receiver

    # Reader queues a waiter
    var fut = receiver.recv()

    # Cancel the future
    waitFor fut.cancelAndWait()

    # Channel is still alive, can send
    sender.send(1)

    # But the future was already cancelled
    expect(CancelledError):
      discard waitFor(fut)

    sender.close()
    receiver.close()

  test "close wakes readers that haven't awaited yet":
    let pair = UnboundedAsyncChannel[int].open()
    var sender = pair.sender
    var receiver = pair.receiver

    # Start a reader but don't await immediately
    var fut = receiver.recv()

    # Close — this should complete the waiter with default
    sender.close()

    check:
      waitFor(fut) == 0

    receiver.close()

  test "items might get stolen":
    let pair = UnboundedAsyncChannel[int].open()
    var sender = pair.sender
    var receiver = pair.receiver

    # Start a reader but don't await immediately
    var fut = receiver.recv()

    sender.send(42) # Wakes the queued recv

    # ...however, since the event loop is not working, another recv will
    # steal the item!
    var fut2 = receiver.recv()
    check:
      fut2.finished()

    waitFor sleepAsync(1.millis) # run the loop for a bit

    check:
      not fut.finished() # Still queued

    sender.send(43) # we should not have lost the recv

    check:
      waitFor(fut) == 43

    sender.close()
    receiver.close()

  test "cancellation with inflight waiter":
    let pair = UnboundedAsyncChannel[int].open()
    var sender = pair.sender
    var receiver = pair.receiver

    # Start a reader but don't await immediately
    var
      fut = receiver.recv()
      fut2 = receiver.recv()

    sender.send(42) # Wakes the queued recv
    waitFor fut.cancelAndWait() # The first future is cancelled

    expect(CancelledError):
      discard waitFor(fut)

    check:
      waitFor(fut2) == 42 # Fut2 should get the item

    sender.close()
    receiver.close()

  test "Destroying senders closes only when the last one goes":
    var sender: USender[int]
    var receiver: UReceiver[int]
    block:
      let pair = UnboundedAsyncChannel[int].open()
      sender = pair.sender
      receiver = pair.receiver

    sender.send(42)
    var copy = sender # second live sender handle
    copy.send(100)

    # Destroying the original sender copy must not close the sending side:
    # `copy` is still live.
    sender = default(USender[int])
    check:
      not copy.closed()
    copy.send(7)

    # Destroying the last sender closes the sending side: receivers drain
    # the queued items, then see the end-of-stream sentinel.
    copy = default(USender[int])
    GC_fullCollect() # release any heap-held handle copies
    check:
      waitFor(receiver.recv()) == 42
      waitFor(receiver.recv()) == 100
      waitFor(receiver.recv()) == 7
      waitFor(receiver.recv()) == 0

    receiver.close()

  test "Destroying the last receiver closes the receiving side":
    let pair = UnboundedAsyncChannel[int].open()
    var sender = pair.sender
    var receiver = pair.receiver

    receiver = default(UReceiver[int])
    GC_fullCollect() # release any heap-held handle copies
    sender.send(42) # silently dropped: no receiver left
    check:
      not sender.closed()

    sender.close()

  test "cancelled waiter does not consume the item":
    let pair = UnboundedAsyncChannel[int].open()
    var sender = pair.sender
    var receiver = pair.receiver

    var fut = receiver.recv()
    waitFor fut.cancelAndWait()

    sender.send(1)
    # A fresh receiver gets the item; the cancelled future does not.
    check:
      waitFor(receiver.recv()) == 1
    expect(CancelledError):
      discard waitFor(fut)

    sender.close()
    receiver.close()

  test "in-flight cancellation then destroy handles and reuse":
    block:
      let pair = UnboundedAsyncChannel[int].open()
      var sender = pair.sender
      var receiver = pair.receiver

      var
        fut = receiver.recv()
        fut2 = receiver.recv()

      sender.send(42) # wakes fut (scheduled, not yet run)
      waitFor fut.cancelAndWait() # cancel it in flight
      expect(CancelledError):
        discard waitFor(fut)
      check:
        waitFor(fut2) == 42 # the item is not lost

      sender.close()
      receiver.close()

    # All handles are gone and the wake bookkeeping must be settled: a fresh
    # channel works end to end.
    GC_fullCollect()
    let pair = UnboundedAsyncChannel[int].open()
    var sender = pair.sender
    var receiver = pair.receiver
    sender.send(7)
    check:
      waitFor(receiver.recv()) == 7
    sender.close()
    receiver.close()

  test "self-assignment is a no-op":
    let pair = UnboundedAsyncChannel[int].open()
    var sender = pair.sender
    var receiver = pair.receiver

    sender = sender
    receiver = receiver

    check:
      not sender.closed()
      not receiver.closed()
    sender.send(42)
    check:
      waitFor(receiver.recv()) == 42

    sender.close()
    receiver.close()

  test "release drops a handle and is idempotent":
    var sender: USender[int]
    var receiver: UReceiver[int]
    block:
      let pair = UnboundedAsyncChannel[int].open()
      sender = pair.sender
      receiver = pair.receiver

    sender.send(42)
    var copy = sender # second live sender handle
    sender.release()
    check sender.closed() # released handle is neutralised
    check not copy.closed() # the other copy keeps the sending side alive
    copy.send(7)

    copy.release()
    copy.release() # idempotent: releasing again is a no-op
    check:
      waitFor(receiver.recv()) == 42
      waitFor(receiver.recv()) == 7
      waitFor(receiver.recv()) == 0 # last sender released: drained, then EOS

    receiver.release()
    receiver.release()
    check receiver.closed()
    check receiver.done()

  test "release on a default handle is a no-op":
    var sender: USender[int]
    var receiver: UReceiver[int]
    sender.release()
    receiver.release()
    check sender.closed()
    check receiver.closed()

  test "done() tracks senders gone and drained queue":
    let pair = UnboundedAsyncChannel[int].open()
    var sender = pair.sender
    var receiver = pair.receiver

    check not receiver.done() # Sender still live
    sender.send(42)
    check not receiver.done() # Item queued

    # Destroying the last sender ends sending, but does not set `closed`.
    sender = default(USender[int])
    GC_fullCollect() # release any heap-held handle copies
    check not receiver.closed()
    check not receiver.done() # Still one queued item
    check waitFor(receiver.recv()) == 42
    check receiver.done() # All senders gone and drained
    check waitFor(receiver.recv()) == 0

    receiver.close()

  test "done() after close":
    let pair = UnboundedAsyncChannel[int].open()
    var sender = pair.sender
    var receiver = pair.receiver

    sender.send(1)
    sender.close()
    # `close` sets a single flag: closing the sender closes it for the
    # receiver too, but the queued item must drain first.
    check receiver.closed()
    check not receiver.done()
    check waitFor(receiver.recv()) == 1
    check receiver.done()
    check waitFor(receiver.recv()) == 0

    receiver.close()

## Thread-safe MPMC channels for Chronos.
##
## The implementations live in submodules and are re-exported here, so a
## plain ``import asyncchannels`` provides the whole API:
##
## * ``asyncchannels/unbounded`` - `UnboundedAsyncChannel[TMsg].open()` returns a
##   `(sender, receiver)` handle pair; sends never block.
## * ``asyncchannels/bounded`` - `BoundedAsyncChannel[TMsg].open(bound)` returns a
##   `(sender, receiver)` handle pair; provides backpressure.
## * ``asyncchannels/legacy`` - deprecated single-handle `AsyncChannel`
##   API as on `master`, kept for migration.
##
## New code should use the sender/receiver handle API directly.

import asyncchannels/[bounded, legacy, unbounded]

export bounded, legacy, unbounded

# Lists as queues

A list is a sequence of values in order. Push to one end and pop from the other, and you have a queue: jobs wait their turn, and workers take them one at a time.

```redis Line up for bath time
RPUSH tutorial:baths biscuit waffles noodle
LRANGE tutorial:baths 0 -1
```

`RPUSH` adds to the right end. `LRANGE` with `0 -1` lists everything, first to last.

<!-- page -->

## Taking turns

```redis Next in the tub
LPOP tutorial:baths
LLEN tutorial:baths
LRANGE tutorial:baths 0 -1
```

A worker with nothing to do can wait for work instead of asking over and over. `BLPOP` waits until something arrives, or until its timeout, here 5 seconds:

```redis Wait for the next bath
BLPOP tutorial:baths 5
```

There are still pugs in line, so it answers at once. Run it twice more and the third one waits the full 5 seconds before answering `(nil)`. Press ⌘. to stop a wait early.

<!-- page -->

## Not losing a job

If a worker pops a job and then crashes, the job is gone. `LMOVE` takes the job and puts it on an “in progress” list in one step, so nothing is lost; the worker removes it from there when it’s done.

```redis Start a job safely
RPUSH tutorial:jobs "brush teeth" "trim nails"
LMOVE tutorial:jobs tutorial:jobs:doing LEFT RIGHT
LRANGE tutorial:jobs:doing 0 -1
```

```redis Finish it
LREM tutorial:jobs:doing 1 "brush teeth"
LRANGE tutorial:jobs:doing 0 -1
```

A list can also keep only the newest few items. `LTRIM` cuts it down to size:

```redis Keep the last three barks
LPUSH tutorial:barks woof yip arf ruff boof
LTRIM tutorial:barks 0 2
LRANGE tutorial:barks 0 -1
```

<!-- page -->

## Tidying up

```redis Delete this tutorial’s lists
DEL tutorial:baths tutorial:jobs tutorial:jobs:doing tutorial:barks
```

Next: [sets and sorted sets](puggledb:tutorial?id=redis-tutorial-sets), and a leaderboard for treats.

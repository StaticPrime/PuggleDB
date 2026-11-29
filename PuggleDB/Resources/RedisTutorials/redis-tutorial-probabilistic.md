# Probabilistic structures

Some questions don’t need an exact answer: “have we seen this before?”, “about how many?”, “which are the most common?” Probabilistic structures answer them in a tiny, fixed amount of memory, however much you add, in exchange for a small, known error.

## Have we seen it?

A Bloom filter says “maybe” or “definitely not”. It never forgets something it was told, but now and then it says “maybe” about something it wasn’t.

```redis Places Biscuit has sniffed
BF.RESERVE tutorial:sniffed 0.01 1000
BF.MADD tutorial:sniffed lamp-post hydrant oak-tree
BF.EXISTS tutorial:sniffed hydrant
BF.EXISTS tutorial:sniffed mailbox
```

The 0.01 asks for a “maybe” that’s wrong no more than 1 time in 100, for up to 1,000 places.

<!-- page -->

## About how many?

A HyperLogLog counts different things, each counted once, in about 12 KB however many there are.

```redis Different visitors on Monday
PFADD tutorial:visitors:monday biscuit waffles noodle biscuit pickle waffles
PFCOUNT tutorial:visitors:monday
```

A count-min sketch counts how often each thing comes up:

```redis Who barks the most?
CMS.INITBYPROB tutorial:barks 0.001 0.01
CMS.INCRBY tutorial:barks biscuit 3 waffles 1 noodle 5
CMS.QUERY tutorial:barks biscuit waffles noodle
```

<!-- page -->

## The most common, and the middle

Top-K keeps the most frequent few:

```redis Favorite toys
TOPK.RESERVE tutorial:toys 3
TOPK.ADD tutorial:toys duck rope duck ball duck rope frisbee
TOPK.LIST tutorial:toys WITHCOUNT
```

A t-digest estimates percentiles, like the typical nap or the longest tenth:

```redis How long are naps?
TDIGEST.CREATE tutorial:naps
TDIGEST.ADD tutorial:naps 20 35 45 50 60 90 120
TDIGEST.QUANTILE tutorial:naps 0.5 0.9
```

<!-- page -->

## Tidying up

```redis Delete this tutorial’s keys
DEL tutorial:sniffed tutorial:visitors:monday tutorial:barks tutorial:toys tutorial:naps
```

That’s every tutorial. Open the [Command Helper](puggledb:helper) to explore the rest of what your server can do.

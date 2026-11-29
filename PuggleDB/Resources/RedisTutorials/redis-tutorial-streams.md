# Streams and consumer groups

A stream is a log: entries are added at the end and stay in order, each with an ID made of the time it was added and a counter. Readers can go back over it, or wait for what comes next.

```redis Log a few walks
XADD tutorial:walks * pug biscuit minutes 20
XADD tutorial:walks * pug waffles minutes 35
XADD tutorial:walks * pug biscuit minutes 15
XRANGE tutorial:walks - +
```

The `*` asks Redis to choose the ID. `XRANGE` with `-` and `+` reads from the first entry to the last.

<!-- page -->

## Sharing the work

A consumer group shares a stream’s entries among its readers: each entry goes to one reader, and Redis remembers which ones each reader still has to finish.

```redis A group of walk counters
XGROUP CREATE tutorial:walks counters 0
XREADGROUP GROUP counters alice COUNT 2 STREAMS tutorial:walks >
```

The `>` asks for entries nobody in the group has had yet. Alice got two; the third is still waiting for someone.

```redis What’s still to finish
XPENDING tutorial:walks counters
```

<!-- page -->

## Finishing an entry

When Alice is done with an entry, she acknowledges it, and it leaves the pending list. Copy one of the IDs from the `XREADGROUP` card into this command (it’s here to copy, not to run as it is):

```redis [executable=false] Acknowledge an entry
XACK tutorial:walks counters 1764331200000-0
```

Streams can grow forever, so it’s usual to trim them. This keeps the newest 1,000 entries:

```redis Keep the stream short
XTRIM tutorial:walks MAXLEN 1000
XLEN tutorial:walks
```

Streams keep their entries for readers who come later. For messages that only matter to whoever is listening right now, use [Pub/Sub](puggledb:pubsub?channel=tutorial:barks) instead.

<!-- page -->

## Tidying up

```redis Delete the stream
DEL tutorial:walks
```

Next: [JSON documents](puggledb:tutorial?id=redis-tutorial-json).

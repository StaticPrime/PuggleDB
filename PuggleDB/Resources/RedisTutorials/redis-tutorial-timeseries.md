# Time series

A time series keeps numbers with the time each was taken: temperatures, prices, how often a pug barks. Redis keeps them compact, and can average, sum or count them over any stretch of time.

```redis A thermometer in the pug bed
TS.CREATE tutorial:bed:temperature LABELS room bedroom sensor bed
TS.MADD tutorial:bed:temperature 1767250800000 20.5 tutorial:bed:temperature 1767251100000 21.0 tutorial:bed:temperature 1767251400000 21.8 tutorial:bed:temperature 1767251700000 22.6 tutorial:bed:temperature 1767252000000 23.1 tutorial:bed:temperature 1767252300000 22.4 tutorial:bed:temperature 1767252600000 21.9 tutorial:bed:temperature 1767252900000 21.2
```

Timestamps are milliseconds since 1970; these are a morning, five minutes apart. A sample added now can use `*` instead.

<!-- page -->

## Reading a range

```redis The whole morning
TS.RANGE tutorial:bed:temperature - +
```

The card opens as a chart. Switch it to Text and the Workbench remembers, for this database, until you switch back.

Redis can sum up the readings too: here, the average of each quarter hour.

```redis Quarter-hour averages
TS.RANGE tutorial:bed:temperature - + AGGREGATION avg 900000
```

<!-- page -->

## Many series at once

Labels describe a series, and `TS.MRANGE` reads every series whose labels match.

```redis A second sensor, by the water bowl
TS.CREATE tutorial:bowl:temperature LABELS room kitchen sensor bowl
TS.MADD tutorial:bowl:temperature 1767250800000 18.9 tutorial:bowl:temperature 1767251700000 19.6 tutorial:bowl:temperature 1767252600000 20.3
TS.MRANGE - + FILTER sensor=(bed,bowl)
```

One thing to know: Redis finds series by label in every database of the server, not only the one you’re in, so give labels that tell your series apart.

```redis The latest reading of each
TS.MGET FILTER sensor=(bed,bowl)
```

<!-- page -->

## Tidying up

```redis Delete both series
DEL tutorial:bed:temperature tutorial:bowl:temperature
```

Next: [probabilistic structures](puggledb:tutorial?id=redis-tutorial-probabilistic), for counting a lot in very little room.

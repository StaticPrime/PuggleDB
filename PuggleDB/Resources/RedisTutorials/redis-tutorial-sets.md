# Sets and sorted sets

A set holds unique values in no particular order. Adding the same value twice keeps one copy, which makes sets good at answering “is this in there?” and “what do these have in common?”

```redis Who knows which tricks
SADD tutorial:tricks:biscuit sit roll "high five"
SADD tutorial:tricks:waffles sit "play dead" "high five"
SISMEMBER tutorial:tricks:biscuit roll
SINTER tutorial:tricks:biscuit tutorial:tricks:waffles
```

`SINTER` finds the tricks both pugs know. `SUNION` would list every trick either knows, and `SDIFF` the ones only Biscuit knows.

<!-- page -->

## A treat leaderboard

A sorted set gives each member a score and keeps them in order by it. That’s a leaderboard, ready to read from the top.

```redis Treats earned this week
ZADD tutorial:leaderboard 12 biscuit 9 waffles 15 noodle 4 pickle
ZRANGE tutorial:leaderboard 0 2 REV WITHSCORES
```

`REV` reads from the highest score down, so this is the top three.

```redis Biscuit learns a new trick
ZINCRBY tutorial:leaderboard 5 biscuit
ZREVRANK tutorial:leaderboard biscuit
ZSCORE tutorial:leaderboard biscuit
```

`ZREVRANK` counts from 0, so 0 means first place. Well done, Biscuit.

<!-- page -->

## Ranges of scores

You can ask for members by score instead of position: here, every pug with at least 10 treats.

```redis The ten-treat club
ZRANGE tutorial:leaderboard 10 +inf BYSCORE WITHSCORES
ZCOUNT tutorial:leaderboard 10 +inf
```

<!-- page -->

## Tidying up

```redis Delete this tutorial’s sets
DEL tutorial:tricks:biscuit tutorial:tricks:waffles tutorial:leaderboard
```

Next: [streams and consumer groups](puggledb:tutorial?id=redis-tutorial-streams), a log that many readers can share.

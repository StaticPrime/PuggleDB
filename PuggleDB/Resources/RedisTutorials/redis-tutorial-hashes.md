# Hashes for objects

A hash keeps fields and their values under one key, like a small record. It’s the natural home for a user, a product or a pug.

```redis Biscuit’s profile
HSET tutorial:pug:biscuit name "Biscuit" age 3 color fawn toy "squeaky duck"
HGETALL tutorial:pug:biscuit
```

`HSET` answers with how many fields it added. `HGETALL` lists every field and its value.

<!-- page -->

## Reading and changing fields

You don’t have to read the whole hash to get one field, or write it all to change one.

```redis Just the name and the toy
HGET tutorial:pug:biscuit name
HMGET tutorial:pug:biscuit name toy
```

Numbers in a hash count just as strings do:

```redis Happy birthday, Biscuit
HINCRBY tutorial:pug:biscuit age 1
HGET tutorial:pug:biscuit age
```

And fields come and go on their own:

```redis The duck went missing
HEXISTS tutorial:pug:biscuit toy
HDEL tutorial:pug:biscuit toy
HEXISTS tutorial:pug:biscuit toy
```

<!-- page -->

## Fields that expire

From Redis 7.4, a single field can expire while the rest of the hash stays.

```redis A mood that passes
HSET tutorial:pug:biscuit mood sleepy
HEXPIRE tutorial:pug:biscuit 120 FIELDS 1 mood
HTTL tutorial:pug:biscuit FIELDS 1 mood
```

`HTTL` answers with the seconds left for each field you name. On an older server these commands aren’t there, and the cards say so.

<!-- page -->

## Tidying up

```redis Delete Biscuit’s profile
DEL tutorial:pug:biscuit
```

Next: [lists as queues](puggledb:tutorial?id=redis-tutorial-lists), for when things need to wait their turn.

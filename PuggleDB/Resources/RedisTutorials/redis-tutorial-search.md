# Searching with indexes

An index lets Redis find keys by what’s in them: every pug in Portland, the youngest first, without reading every key. Indexes read hashes or JSON documents whose names start with a prefix, and keep up as they change.

Search indexes only read database 0, so run this tutorial there.

```redis Three pugs to find
HSET tutorial:search:pug:1 name Biscuit age 3 city Portland toy duck
HSET tutorial:search:pug:2 name Waffles age 5 city Seattle toy rope
HSET tutorial:search:pug:3 name Noodle age 2 city Portland toy ball
```

<!-- page -->

## Making an index

The schema says which fields to index and how: `TEXT` for words, `NUMERIC` for numbers and ranges, `TAG` for exact values.

```redis An index of pugs
FT.CREATE tutorial:idx:pugs ON HASH PREFIX 1 tutorial:search:pug: SCHEMA name TEXT SORTABLE age NUMERIC SORTABLE city TAG toy TAG
FT.INFO tutorial:idx:pugs
```

`FT.INFO`’s card shows the index as a table: what it reads, its fields, and how many documents it holds.

<!-- page -->

## Asking questions

```redis Who lives in Portland?
FT.SEARCH tutorial:idx:pugs "@city:{Portland}"
```

```redis Young pugs, youngest first
FT.SEARCH tutorial:idx:pugs "@age:[0 3]" SORTBY age ASC
```

```redis Pugs per city
FT.AGGREGATE tutorial:idx:pugs "*" GROUPBY 1 @city REDUCE COUNT 0 AS pugs
```

Search results open as a table. With the caret in a search, ⇧⌘E explains how Redis will run it, and ⌥⇧⌘E profiles where it spends its time:

```redis How a search runs
FT.EXPLAIN tutorial:idx:pugs "@city:{Portland} @age:[0 3]"
```

<!-- page -->

## Tidying up

Dropping an index leaves its keys alone, so they’re deleted too.

```redis Delete the index and its pugs
FT.DROPINDEX tutorial:idx:pugs
DEL tutorial:search:pug:1 tutorial:search:pug:2 tutorial:search:pug:3
```

Next: [vector similarity](puggledb:tutorial?id=redis-tutorial-vectors), to find things that are alike.

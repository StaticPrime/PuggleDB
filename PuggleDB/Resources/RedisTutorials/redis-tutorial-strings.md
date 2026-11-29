# Strings and counters

A string is Redis’s simplest value: one key, one value. The value can be text, a number or any bytes at all, up to 512 MB, though most are small.

Every key in these tutorials starts with `tutorial:`, so they’re easy to find in the [Browser](puggledb:browser?pattern=tutorial:*) and easy to tidy away at the end.

```redis Say hello
SET tutorial:greeting "Hello from the pug house"
GET tutorial:greeting
```

Run puts each command’s reply in a card in the Workbench. `SET` answers `OK`, and `GET` gives the value back.

<!-- page -->

## Counting

When a string holds a whole number, Redis can count with it. `INCR` adds one and answers with the new total, all in one step, so two apps counting at once never lose a count.

```redis Count Biscuit’s walks
SET tutorial:pug:biscuit:walks 0
INCR tutorial:pug:biscuit:walks
INCRBY tutorial:pug:biscuit:walks 2
GET tutorial:pug:biscuit:walks
```

A number at the start of a line runs the command that many times. Biscuit had a good day:

```redis Five treats in a row
5 INCR tutorial:pug:biscuit:treats
DECR tutorial:pug:biscuit:treats
GET tutorial:pug:biscuit:treats
```

`INCRBYFLOAT` does the same with decimals, if your pug counts in halves.

<!-- page -->

## Keys that expire

A key can have a time to live: when it runs out, Redis deletes the key by itself. That’s handy for sessions, caches and naps.

```redis A nap that ends by itself
SET tutorial:pug:biscuit:napping yes EX 60
TTL tutorial:pug:biscuit:napping
```

`TTL` says how many seconds are left. Run it again in a little while and watch it count down.

`NX` sets a key only when it doesn’t exist yet, which makes a simple lock. Only one pug gets the ball:

```redis Who gets the ball?
SET tutorial:ball:holder biscuit NX EX 30
SET tutorial:ball:holder waffles NX EX 30
GET tutorial:ball:holder
```

The second `SET` answers `(nil)`: Biscuit had it first.

<!-- page -->

## Tidying up

That’s strings! These commands delete the keys this tutorial made.

```redis Delete this tutorial’s keys
DEL tutorial:greeting tutorial:pug:biscuit:walks tutorial:pug:biscuit:treats tutorial:pug:biscuit:napping tutorial:ball:holder
```

Next, keep a whole pug’s details under one key with [hashes](puggledb:tutorial?id=redis-tutorial-hashes). The [Command Helper](puggledb:helper?command=SET) shows every option `SET` takes.

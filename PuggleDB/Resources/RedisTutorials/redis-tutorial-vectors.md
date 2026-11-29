# Vector similarity

A vector is a list of numbers that describes something. Things that are alike get vectors that point the same way, so “find the most similar” becomes “find the nearest vectors”. Real vectors come from a model and have hundreds of numbers; ours have three: how playful, how sleepy and how hungry each pug is.

Redis 8 keeps vectors in vector sets:

```redis Describe four pugs
VADD tutorial:pug:traits VALUES 3 0.9 0.2 0.7 biscuit
VADD tutorial:pug:traits VALUES 3 0.3 0.9 0.4 waffles
VADD tutorial:pug:traits VALUES 3 0.8 0.3 0.9 noodle
VADD tutorial:pug:traits VALUES 3 0.1 0.8 0.2 pickle
VCARD tutorial:pug:traits
```

<!-- page -->

## Finding look-alikes

Who’s most like a playful, hungry pug? The scores run from 0 to 1, 1 being identical.

```redis Playful and hungry
VSIM tutorial:pug:traits VALUES 3 0.85 0.25 0.8 WITHSCORES COUNT 3
```

Or start from a pug you know:

```redis Pugs like Waffles
VSIM tutorial:pug:traits ELE waffles WITHSCORES COUNT 2
```

<!-- page -->

## Vectors in a search index

A search index can hold vectors too, next to the other fields, so one query can mix “like this” with “in Portland”. Here the vectors are arrays in JSON documents:

```redis Documents with vectors
JSON.SET tutorial:vec:pug:1 $ '{"name":"Biscuit","traits":[0.9,0.2,0.7]}'
JSON.SET tutorial:vec:pug:2 $ '{"name":"Waffles","traits":[0.3,0.9,0.4]}'
JSON.SET tutorial:vec:pug:3 $ '{"name":"Noodle","traits":[0.8,0.3,0.9]}'
FT.CREATE tutorial:idx:traits ON JSON PREFIX 1 tutorial:vec:pug: SCHEMA $.name AS name TEXT $.traits AS traits VECTOR FLAT 6 TYPE FLOAT32 DIM 3 DISTANCE_METRIC COSINE
```

The query’s vector goes in as bytes: three 32-bit numbers, written here with `\x` escapes.

```redis The two nearest
FT.SEARCH tutorial:idx:traits "*=>[KNN 2 @traits $vec AS distance]" PARAMS 2 vec "\x9a\x99\x59\x3f\x00\x00\x80\x3e\xcd\xcc\x4c\x3f" SORTBY distance RETURN 2 name distance DIALECT 2
```

<!-- page -->

## Tidying up

```redis Delete the vectors and the index
DEL tutorial:pug:traits
FT.DROPINDEX tutorial:idx:traits
DEL tutorial:vec:pug:1 tutorial:vec:pug:2 tutorial:vec:pug:3
```

Next: [time series](puggledb:tutorial?id=redis-tutorial-timeseries).

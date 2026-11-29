# JSON documents

Redis can keep a whole JSON document under one key, and read or change any part of it without sending the rest. Paths start at `$`, the document itself.

```redis A pug as a document
JSON.SET tutorial:pug:noodle $ '{"name":"Noodle","age":2,"toys":["rope","ball"],"vet":{"name":"Dr. Paws","visits":3}}'
JSON.GET tutorial:pug:noodle
```

The Workbench shows `JSON.GET`’s reply as a tree: open and close its objects and arrays, or switch the card to Text to see it as the server sent it.

<!-- page -->

## Reaching inside

```redis Just the vet
JSON.GET tutorial:pug:noodle $.vet.name
```

Changes happen right where they’re needed:

```redis Another vet visit, and a new toy
JSON.NUMINCRBY tutorial:pug:noodle $.vet.visits 1
JSON.ARRAPPEND tutorial:pug:noodle $.toys '"frisbee"'
JSON.GET tutorial:pug:noodle $.toys
```

A path can match many places at once: `$..name` finds every `name`, however deep.

```redis Every name in the document
JSON.GET tutorial:pug:noodle $..name
```

<!-- page -->

## Many documents at once

`JSON.MGET` reads the same path from several keys in one round trip.

```redis Two pugs’ names
JSON.SET tutorial:pug:pickle $ '{"name":"Pickle","age":7,"toys":[]}'
JSON.MGET tutorial:pug:noodle tutorial:pug:pickle $.name
```

<!-- page -->

## Tidying up

```redis Delete the documents
DEL tutorial:pug:noodle tutorial:pug:pickle
```

Next: [searching with indexes](puggledb:tutorial?id=redis-tutorial-search), to find documents by what’s in them.

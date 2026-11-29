import Foundation
import Testing
@testable import PuggleDBKit

/// Sends the same scripted commands to the sample server and to a real Redis 8 (`PUGGLEDB_LIVE_REDIS_URI`), on
/// connections of their own in both protocols, and compares the replies: the sample must answer as Redis does, error
/// texts included.
@Suite("Live: Redis sample server against a real server", .enabled(if: RedisLive.isAvailable), .timeLimit(.minutes(3)))
struct RedisSampleLiveComparisonTests {
    /// How a step's replies are compared.
    enum Check {
        /// Equal replies.
        case exact
        /// Both errors or both not; the contents may differ (times, IDs, random picks).
        case kind
        /// Equal once array elements are sorted (order Redis doesn't promise).
        case unordered
        /// A SCAN-style reply: cursors both 0, the same names in any order.
        case scanComplete
        /// The real reply has every field the sample's has, with the same value (the real server may add newer fields).
        case subset
        /// The sample's reply is the same kind of value with the same number of elements.
        case shape
    }

    static let script: [(String, Check)] = [
        // Connection
        ("PING", .exact), ("PING hello", .exact), ("PING a b", .exact), ("ECHO hi", .exact), ("ECHO", .exact),
        ("SELECT abc", .exact), ("SELECT 99", .exact),
        ("CLIENT SETNAME \"a b\"", .exact), ("CLIENT SETNAME probe", .exact), ("CLIENT GETNAME", .exact), ("CLIENT NOPE", .exact),
        ("CLIENT SETNAME", .exact), ("CLIENT KILL 1.2.3.4:5", .exact), ("CLIENT KILL ID 99999", .exact), ("CLIENT ID", .kind),
        ("FOO a b", .exact), ("foo", .exact),
        // Keys
        ("SET a 1", .exact), ("SET b 2", .exact), ("DEL a b c", .exact), ("DEL", .exact), ("EXISTS a a b", .exact),
        ("SET a 1", .exact), ("TYPE a", .exact), ("TYPE nope", .exact), ("RENAME nope x", .exact), ("RENAME a a", .exact),
        ("RENAME a b", .exact), ("RENAMENX b b", .exact), ("SET c 3", .exact), ("RENAMENX b c", .exact), ("COPY b d", .exact),
        ("COPY b d", .exact), ("COPY b d REPLACE", .exact), ("COPY b d DB 99", .exact), ("COPY b d DB x", .exact), ("COPY b d FOO", .exact),
        ("COPY b b", .exact), ("EXPIRE b 100", .exact), ("TTL b", .exact), ("EXPIRE b 100 NX", .exact), ("EXPIRE b 200 XX", .exact),
        ("EXPIRE b 50 GT", .exact), ("EXPIRE b 50 LT", .exact), ("EXPIRE b 50 NX XX", .exact), ("EXPIRE b 50 GT LT", .exact),
        ("EXPIRE b 50 FOO", .exact), ("EXPIRE b abc", .exact), ("EXPIRE b 9223372036854775807", .exact),
        ("PEXPIRE b 9223372036854775807", .exact), ("EXPIRE nope 10", .exact), ("PERSIST b", .exact), ("PERSIST b", .exact),
        ("TTL b", .exact), ("TTL nope", .exact), ("PTTL nope", .exact), ("EXPIRETIME b", .exact), ("PEXPIREAT d 99999999999999", .exact),
        ("EXPIRETIME d", .exact), ("PEXPIRETIME d", .exact), ("SET e 1", .exact), ("EXPIRE e -1", .exact), ("EXISTS e", .exact),
        ("TOUCH b c nope", .exact), ("UNLINK c", .exact),
        ("SCAN 0 COUNT 1000", .scanComplete), ("SCAN abc", .exact), ("SCAN -1", .exact), ("SCAN 18446744073709551616", .exact),
        ("SCAN 0 COUNT 0", .exact), ("SCAN 0 COUNT abc", .exact), ("SCAN 0 MATCH", .exact), ("SCAN 0 FOO bar", .exact),
        ("SCAN 0 COUNT 1000 TYPE string", .scanComplete), ("SCAN 0 COUNT 1000 TYPE nonsense", .scanComplete),
        ("KEYS *", .unordered), ("KEYS b*", .unordered), ("DBSIZE", .exact), ("DBSIZE x", .exact), ("RANDOMKEY", .kind),
        ("FLUSHDB FOO", .exact), ("OBJECT ENCODING b", .exact), ("OBJECT ENCODING nope", .exact), ("OBJECT FOO b", .exact),
        ("OBJECT REFCOUNT b", .exact), ("OBJECT FREQ b", .exact), ("MEMORY USAGE nope", .exact), ("MEMORY USAGE b", .shape),
        ("MEMORY USAGE b SAMPLES x", .exact), ("MEMORY USAGE b FOO", .exact), ("MEMORY FOO", .exact),
        // Strings
        ("SET s hello EX 0", .exact), ("SET s hello EX -1", .exact), ("SET s hello EX abc", .exact), ("SET s hello PX 0", .exact),
        ("SET s hello EX 10 PX 100", .exact), ("SET s hello NX XX", .exact), ("SET s hello EX 10 KEEPTTL", .exact), ("SET s hello EX", .exact),
        ("SET s hello FOO", .exact), ("SET s hello EX 10", .exact), ("TTL s", .exact), ("SET s world KEEPTTL", .exact), ("TTL s", .exact),
        ("SET s again", .exact), ("TTL s", .exact), ("SET s v1 NX", .exact), ("SET s v2 XX", .exact), ("SET s2 v XX", .exact),
        ("SET s v3 GET", .exact), ("SET nosuch v GET", .exact), ("SET s v4 NX GET", .exact), ("SET s x EXAT 0", .exact),
        ("SET s x EX 9223372036854775807", .exact), ("SET str \"Hello World\"", .exact), ("GETRANGE str 0 4", .exact),
        ("GETRANGE str -5 -1", .exact), ("GETRANGE str 5 2", .exact), ("GETRANGE str 0 100", .exact), ("GETRANGE str -100 2", .exact),
        ("GETRANGE missing 0 10", .exact), ("GETRANGE str x 1", .exact), ("GETRANGE str 20 30", .exact), ("GETRANGE str -1 -5", .exact),
        ("SETRANGE str 6 Redis", .exact), ("GET str", .exact), ("SETRANGE str 20 X", .exact), ("GET str", .exact),
        ("SETRANGE str -1 x", .exact), ("SETRANGE fresh 0 \"\"", .exact), ("EXISTS fresh", .exact), ("SETRANGE fresh 3 ab", .exact),
        ("GET fresh", .exact), ("SETRANGE str 536870912 x", .exact), ("STRLEN str", .exact), ("STRLEN nope", .exact), ("APPEND str !!", .exact),
        ("APPEND newstr abc", .exact), ("OBJECT ENCODING newstr", .exact), ("OBJECT ENCODING str", .exact),
        ("INCR n", .exact), ("INCRBY n 10", .exact), ("INCRBY n abc", .exact), ("DECR n", .exact), ("DECRBY n 5", .exact),
        ("SET f 1.5", .exact), ("INCR f", .exact), ("SET big 9223372036854775807", .exact), ("INCR big", .exact),
        ("SET small -9223372036854775808", .exact), ("DECR small", .exact), ("DECRBY n -9223372036854775808", .exact),
        ("SET sp \" 1\"", .exact), ("INCR sp", .exact), ("SET lead 01", .exact), ("INCR lead", .exact), ("INCRBYFLOAT f 2.25", .exact),
        ("INCRBYFLOAT f abc", .exact), ("INCRBYFLOAT f inf", .exact), ("INCRBYFLOAT newf 3.0", .exact), ("INCRBYFLOAT newf 1e3", .exact),
        ("INCRBYFLOAT newf 0.1", .exact), ("SET dec 0.1", .exact), ("INCRBYFLOAT dec 0.2", .exact), ("SET e 5.0e3", .exact),
        ("INCRBYFLOAT e 1", .exact), ("OBJECT ENCODING e", .exact), ("MGET s str nope", .exact), ("MSET m1 1 m2 2", .exact),
        ("MSET m1 1 m2", .exact), ("MSETNX m1 1 zz 2", .exact), ("MSETNX y1 1 z1 2", .exact), ("GETDEL m1", .exact), ("GETDEL m1", .exact),
        ("GETEX m2 EX 100", .exact), ("TTL m2", .exact), ("GETEX m2 PERSIST", .exact), ("TTL m2", .exact), ("GETSET m2 new", .exact),
        ("SETNX m2 x", .exact), ("SETEX m2 10 v", .exact), ("SETEX m2 0 v", .exact), ("PSETEX m2 100 v", .exact),
        ("SET plus +5", .exact), ("INCR plus", .exact), ("SET neg -0", .exact), ("INCR neg", .exact),
        // Hashes
        ("HSET h", .exact), ("HSET h f", .exact), ("HSET h f v g", .exact), ("HSET h f v g w", .exact), ("HSET h f v2 n 5", .exact),
        ("HGET h f", .exact), ("HGET h nope", .exact), ("HGET nope f", .exact), ("HMGET h f nope g", .exact), ("HDEL h nope", .exact),
        ("HDEL h g nope", .exact), ("HLEN h", .exact), ("HLEN nope", .exact), ("HGETALL h", .exact), ("HGETALL nope", .exact),
        ("HEXISTS h f", .exact), ("HINCRBY h n 3", .exact), ("HINCRBY h f 1", .exact), ("HINCRBY h newfield 7", .exact),
        ("HINCRBY h n abc", .exact), ("HINCRBY h n 9223372036854775807", .exact), ("HINCRBYFLOAT h n 1.5", .exact),
        ("HINCRBYFLOAT h f 1", .exact), ("HSETNX h f x", .exact), ("HSETNX h z x", .exact), ("HKEYS h", .exact), ("HVALS h", .exact),
        ("HSTRLEN h f", .exact), ("HSCAN h 0", .exact), ("HSCAN h 0 MATCH n*", .exact), ("HSCAN h 0 COUNT 1", .exact),
        ("HSCAN h 0 NOVALUES", .exact), ("HSCAN h abc", .exact), ("HSCAN nope 0", .exact), ("HRANDFIELD nope", .exact),
        ("HRANDFIELD nope 2", .exact), ("HRANDFIELD h 0", .exact), ("HRANDFIELD h abc", .exact), ("HRANDFIELD h 1 FOO", .exact),
        ("HRANDFIELD h 2 WITHVALUES", .shape), ("HMSET h a 1", .exact),
        ("HEXPIRE h 100 FIELDS 1 f", .exact), ("HEXPIRE h 100 FIELDS 2 f nope", .exact), ("HEXPIRE nope 100 FIELDS 1 f", .exact),
        ("HEXPIRE h 100 FIELDS 0", .exact), ("HEXPIRE h 100 FIELDS 3 f n", .exact), ("HEXPIRE h 100 FIELDS 1 f extra", .exact),
        ("HEXPIRE h abc FIELDS 1 f", .exact), ("HEXPIRE h -1 FIELDS 1 f", .exact), ("HEXPIRE h 100 NX FIELDS 1 f", .exact),
        ("HEXPIRE h 200 XX FIELDS 1 f", .exact), ("HEXPIRE h 50 GT FIELDS 1 f", .exact), ("HEXPIRE h 50 LT FIELDS 1 f", .exact),
        ("HEXPIRE h 100 FIELD 1 f", .exact), ("HEXPIRE h 100 FOO FIELDS 1 f", .exact), ("HEXPIRE h 100 NX XX FIELDS 1 f", .exact),
        ("HEXPIRE h 100 FIELDS abc f", .exact), ("HEXPIRE h 9223372036854775807 FIELDS 1 f", .exact),
        ("HTTL h FIELDS 3 f n nope", .exact), ("HTTL h FIELDS 2 f", .exact), ("HTTL h FIELDS 0 f", .exact), ("HTTL h FOO 1 f", .exact),
        ("HPERSIST h FIELDS 3 f n nope", .exact), ("HTTL h FIELDS 1 f", .exact), ("HEXPIRE h 0 FIELDS 1 n", .exact),
        ("HTTL nope FIELDS 1 f", .exact), ("HPERSIST nope FIELDS 1 f", .exact), ("OBJECT ENCODING h", .exact), ("HGET str f", .exact),
        // Lists
        ("LPUSH l", .exact), ("LPUSH l a b c", .exact), ("RPUSH l x y", .exact), ("LRANGE l 0 -1", .exact), ("LRANGE l -100 100", .exact),
        ("LRANGE l 3 1", .exact), ("LRANGE l 10 20", .exact), ("LRANGE l x 1", .exact), ("LRANGE nope 0 -1", .exact), ("LLEN l", .exact),
        ("LINDEX l 0", .exact), ("LINDEX l -1", .exact), ("LINDEX l 100", .exact), ("LINDEX l x", .exact), ("LSET l 0 C", .exact),
        ("LSET l 100 z", .exact), ("LSET nope 0 z", .exact), ("LSET l x z", .exact), ("LPOP l", .exact), ("RPOP l", .exact),
        ("LPOP l 2", .exact), ("LPOP l 0", .exact), ("LPOP l -1", .exact), ("LPOP l x", .exact), ("LPOP nope", .exact),
        ("LPOP nope 2", .exact), ("RPUSH l2 a b a c a", .exact), ("LREM l2 2 a", .exact), ("LRANGE l2 0 -1", .exact),
        ("LREM l2 -1 a", .exact), ("LREM l2 0 zzz", .exact), ("LREM l2 x a", .exact), ("RPUSH l3 a b c", .exact),
        ("LINSERT l3 BEFORE b X", .exact), ("LINSERT l3 AFTER c Y", .exact), ("LINSERT l3 AFTER nope Y", .exact),
        ("LINSERT l3 MIDDLE b Y", .exact), ("LINSERT nope BEFORE a b", .exact), ("LPUSHX nope a", .exact), ("RPUSHX l3 z", .exact),
        ("LPOS l3 b", .exact), ("LPOS l3 b RANK 0", .exact), ("LPOS l3 b COUNT 0", .exact), ("LMOVE l3 l4 LEFT RIGHT", .exact),
        ("RPOP l3 100", .exact), ("EXISTS l3", .exact), ("LPUSH str a", .exact), ("OBJECT ENCODING l4", .exact), ("LTRIM l2 0 0", .exact),
        ("LRANGE l2 0 -1", .exact),
        // Sets
        ("SADD set", .exact), ("SADD set 3 1 2 1", .exact), ("SMEMBERS set", .exact), ("OBJECT ENCODING set", .exact),
        ("SADD set banana apple", .exact), ("SMEMBERS set", .exact), ("OBJECT ENCODING set", .exact), ("SADD t banana apple cherry", .exact),
        ("SMEMBERS t", .exact), ("SREM t apple nope", .exact), ("SMEMBERS t", .exact), ("SCARD t", .exact), ("SISMEMBER t banana", .exact),
        ("SMISMEMBER t banana nope", .exact), ("SSCAN t 0", .exact), ("SSCAN t 0 MATCH b*", .exact), ("SSCAN nope 0", .exact),
        ("SMEMBERS nope", .exact), ("SADD u 10 -5 3 100 0", .exact), ("SMEMBERS u", .exact), ("SSCAN u 0", .exact), ("SINTER u set", .exact),
        ("SUNION t u", .unordered), ("SDIFF set u", .unordered), ("SRANDMEMBER nope", .exact), ("SPOP nope", .exact), ("SMOVE t u banana", .exact),
        // Sorted sets
        ("ZADD z", .exact), ("ZADD z 1", .exact), ("ZADD z 1 a 2", .exact), ("ZADD z abc a", .exact), ("ZADD z nan a", .exact),
        ("ZADD z 1 a 2 b 3 c", .exact), ("ZADD z NX 5 a 4 d", .exact), ("ZADD z XX 6 a 7 e", .exact), ("ZADD z XX NX 1 a", .exact),
        ("ZADD z GT LT 1 a", .exact), ("ZADD z GT NX 1 a", .exact), ("ZADD z CH 6 a 9 f", .exact), ("ZADD z GT CH 1 a 10 b", .exact),
        ("ZADD z LT CH 1 a 10 b", .exact), ("ZADD z INCR 2 a", .exact), ("ZADD z INCR 2 a 3 b", .exact), ("ZADD z NX INCR 2 a", .exact),
        ("ZADD z XX INCR 2 nope", .exact), ("ZADD z INCR inf a", .exact), ("ZADD z INCR -inf a", .exact), ("ZADD z 1 a", .exact),
        ("ZRANGE z 0 -1 WITHSCORES", .exact), ("ZRANGE z 0 -1 REV", .exact), ("ZRANGE z 2 5 BYSCORE", .exact),
        ("ZRANGE z (2 +inf BYSCORE WITHSCORES", .exact), ("ZRANGE z -inf +inf BYSCORE LIMIT 1 2", .exact),
        ("ZRANGE z +inf -inf BYSCORE REV LIMIT 0 2", .exact), ("ZRANGE z 0 -1 LIMIT 0 1", .exact), ("ZRANGE z abc 1 BYSCORE", .exact),
        ("ZRANGE z [a [c BYLEX", .exact), ("ZRANGE z - + BYLEX", .exact), ("ZRANGE z a c BYLEX", .exact), ("ZRANGE z [c [a BYLEX REV", .exact),
        ("ZRANGE z 0 -1 BYLEX BYSCORE", .exact), ("ZRANGE z 0 -1 WITHSCORES BYLEX", .exact), ("ZRANGE z 0 -1 FOO", .exact),
        ("ZRANGE z 0 -1 LIMIT 0", .exact), ("ZREVRANGE z 0 1 WITHSCORES", .exact), ("ZREVRANGE z 0 1 FOO", .exact),
        ("ZRANGEBYSCORE z 1 3 WITHSCORES", .exact), ("ZREVRANGEBYSCORE z 3 1", .exact), ("ZRANGEBYLEX z - +", .exact), ("ZCARD z", .exact),
        ("ZSCORE z a", .exact), ("ZSCORE z nope", .exact), ("ZINCRBY z 2.5 a", .exact), ("ZINCRBY z abc a", .exact),
        ("ZINCRBY z 1 newmember", .exact), ("ZRANK z a", .exact), ("ZRANK z nope", .exact), ("ZRANK z a WITHSCORE", .exact),
        ("ZREVRANK z a", .exact), ("ZREM z a nope", .exact), ("ZSCAN z 0", .exact), ("ZSCAN z 0 MATCH d*", .exact),
        ("ZMSCORE z b nope", .exact), ("ZCOUNT z -inf +inf", .exact), ("ZCOUNT z (1 3", .exact), ("ZLEXCOUNT z - +", .exact),
        ("ZRANGE nope 0 -1", .exact), ("ZADD lex 0 b 0 a 0 c", .exact), ("ZRANGE lex 0 -1 WITHSCORES", .exact), ("ZPOPMIN lex", .exact),
        ("ZPOPMAX lex 5", .exact), ("ZPOPMIN nope", .exact), ("ZADD scores 0.1 m", .exact), ("ZINCRBY scores 0.2 m", .exact),
        ("ZADD scores 1e21 big 1.5e-7 tiny 0.000001 micro 123456789.125 money", .exact), ("ZRANGE scores 0 -1 WITHSCORES", .exact),
        ("OBJECT ENCODING z", .exact),
        // Streams
        ("XADD x", .exact), ("XADD x *", .exact), ("XADD x * f", .exact), ("XADD x 1-1 f v", .exact), ("XADD x 1-1 f v", .exact),
        ("XADD x 1-0 f v", .exact), ("XADD x 0-0 f v", .exact), ("XADD x 1-* f v2", .exact), ("XADD x 2 f v3 g w", .exact),
        ("XADD x abc f v", .exact), ("XADD x 3-abc f v", .exact), ("XADD nope NOMKSTREAM * f v", .exact), ("XADD x MAXLEN abc 9-0 f v", .exact),
        ("XADD x MAXLEN -1 9-0 f v", .exact), ("XADD x MAXLEN 2 MINID 1 10-0 f v", .exact), ("XADD x LIMIT 10 11-0 f v", .exact),
        ("XADD x MAXLEN 3 12-0 f v", .exact), ("XADD x MAXLEN ~ 1 13-0 f v", .exact), ("XLEN x", .exact), ("XRANGE x - +", .exact),
        ("XRANGE x - + COUNT 1", .exact), ("XRANGE x - + COUNT 0", .exact), ("XRANGE x 12 +", .exact), ("XRANGE x (12-0 +", .exact),
        ("XRANGE x abc +", .exact), ("XRANGE x + -", .exact), ("XRANGE nope - +", .exact), ("XREVRANGE x + -", .exact),
        ("XREVRANGE x + - COUNT 1", .exact), ("XLEN nope", .exact), ("XDEL x 12-0 999-0", .exact), ("XDEL x abc", .exact),
        ("XINFO STREAM x", .subset), ("XINFO STREAM nope", .exact), ("XTRIM x MAXLEN 1", .exact), ("XTRIM x", .exact), ("XTRIM x FOO 1", .exact),
        ("XTRIM nope MAXLEN 0", .exact), ("XGROUP CREATE st g $", .exact), ("XGROUP CREATE st g $ MKSTREAM", .exact),
        ("XGROUP CREATE st g $ MKSTREAM", .exact), ("XGROUP CREATE st g2 0 ENTRIESREAD 5", .exact), ("XGROUP CREATE st g3 abc", .exact),
        ("XADD st 1-0 a 1", .exact), ("XADD st 2-0 b 2", .exact), ("XADD st 3-0 c 3", .exact), ("XGROUP CREATE st g4 0", .exact),
        ("XINFO GROUPS st", .exact), ("XINFO GROUPS nope", .exact), ("XREADGROUP GROUP g4 alice COUNT 2 STREAMS st >", .exact),
        ("XREADGROUP GROUP g4 bob STREAMS st >", .exact), ("XREADGROUP GROUP g4 bob STREAMS st >", .exact),
        ("XREADGROUP GROUP g4 alice STREAMS st 0", .exact), ("XREADGROUP GROUP g4 alice STREAMS st 1-0", .exact),
        ("XREADGROUP GROUP nope alice STREAMS st >", .exact), ("XREADGROUP GROUP g4 alice STREAMS nope >", .exact),
        ("XREADGROUP GROUP g4 alice STREAMS s", .exact), ("XINFO GROUPS st", .exact), ("XINFO CONSUMERS st nope", .exact),
        ("XPENDING st g4", .exact), ("XPENDING st nope", .exact), ("XPENDING nope g4", .exact), ("XPENDING st g4 - +", .exact),
        ("XPENDING st g4 - + abc", .exact), ("XPENDING st g", .exact), ("XACK st g4 1-0 9-9", .exact), ("XACK st g4 abc", .exact), ("XACK s g4 abc", .exact), ("XCLAIM s g4 carol 0 abc", .exact),
        ("XACK st nope 1-0", .exact), ("XPENDING st g4", .exact), ("XCLAIM st g4 carol 0 2-0 JUSTID", .exact),
        ("XCLAIM st g4 carol 0 2-0 3-0 IDLE 1000 RETRYCOUNT 5 JUSTID", .exact), ("XCLAIM st g4 dave 0 9-0 FORCE JUSTID", .exact),
        ("XCLAIM st g4 carol 0 abc", .exact), ("XCLAIM st nope carol 0 2-0", .exact), ("XCLAIM st g4 carol abc 2-0", .exact),
        ("XGROUP SETID st g4 0", .exact), ("XGROUP SETID st nope 0", .exact), ("XGROUP SETID st g4 abc", .exact),
        ("XGROUP DELCONSUMER st g4 alice", .exact), ("XGROUP DELCONSUMER st g4 nobody", .exact), ("XGROUP DELCONSUMER st nope x", .exact),
        ("XGROUP CREATECONSUMER st g4 erin", .exact), ("XGROUP CREATECONSUMER st g4 erin", .exact), ("XGROUP DESTROY st g4", .exact),
        ("XGROUP DESTROY st g4", .exact), ("XGROUP DESTROY nope g", .exact), ("XGROUP FOO", .exact), ("XGROUP", .exact), ("XINFO", .exact),
        ("XINFO FOO", .exact), ("XDEL st 2-0", .exact), ("XINFO STREAM st", .subset), ("XREAD COUNT 1 STREAMS st 0", .exact),
        ("XREAD STREAMS st $", .exact), ("XREAD STREAMS st >", .exact),
        // JSON
        ("JSON.SET j $ '{\"name\":\"Biscuit\",\"price\":12.5,\"tags\":[\"a\",\"b\"],\"stock\":{\"count\":3,\"warehouse\":\"north\"},\"active\":true,\"note\":null,\"big\":12345678901234567890}'", .exact),
        ("JSON.GET j", .exact), ("JSON.GET j $", .exact), ("JSON.GET j .", .exact), ("JSON.GET j $.name", .exact), ("JSON.GET j .name", .exact),
        ("JSON.GET j name", .exact), ("JSON.GET j $.tags[0]", .exact), ("JSON.GET j $.tags[-1]", .exact), ("JSON.GET j $.tags[5]", .exact),
        ("JSON.GET j .tags[5]", .exact), ("JSON.GET j $.nope", .exact), ("JSON.GET j .nope", .exact), ("JSON.GET j $.stock.count", .exact),
        ("JSON.GET j .name .price", .kind), ("JSON.GET j $..count", .exact), ("JSON.GET j $.tags[*]", .exact), ("JSON.GET j $.*", .exact),
        ("JSON.GET j INDENT \"  \" NEWLINE \"\\n\" SPACE \" \" $", .exact), ("JSON.GET j $.big", .exact), ("JSON.GET nope $", .exact),
        ("JSON.GET str $", .exact), ("JSON.SET j $.name '\"Pudding\"'", .exact), ("JSON.SET j $.name Pudding", .exact),
        ("JSON.SET j $.newfield 42", .exact), ("JSON.SET j $.a.b 1", .exact), ("JSON.SET j .a.b 1", .exact), ("JSON.SET j $.tags[0] '\"z\"'", .exact),
        ("JSON.SET j $.tags[9] '\"z\"'", .exact), ("JSON.SET j $.name '\"x\"' NX", .exact), ("JSON.SET j $.name '\"x\"' XX", .exact),
        ("JSON.SET j $.zzz 1 XX", .exact), ("JSON.SET j $.zzz 1 NX", .exact), ("JSON.SET j $.name 1 FOO", .exact),
        ("JSON.SET newdoc $.a 1", .exact), ("JSON.SET newdoc $ '[1,2,3]'", .exact), ("JSON.SET newdoc3 $ '{\"a\":1}' XX", .exact),
        ("JSON.SET str $ 1", .exact), ("JSON.SET j $ '{bad json'", .exact), ("JSON.TYPE j", .exact), ("JSON.TYPE j $", .exact),
        ("JSON.TYPE j $.tags", .exact), ("JSON.TYPE j .name", .exact), ("JSON.TYPE j $.nope", .exact), ("JSON.TYPE j .nope", .exact),
        ("JSON.TYPE nope", .exact), ("JSON.TYPE j $.price", .exact), ("JSON.TYPE j $.newfield", .exact), ("JSON.TYPE j $.active", .exact),
        ("JSON.TYPE j $.note", .exact), ("JSON.OBJKEYS j", .exact), ("JSON.OBJKEYS j $", .exact), ("JSON.OBJKEYS j $.tags", .exact),
        ("JSON.OBJKEYS j .tags", .exact), ("JSON.OBJKEYS nope", .exact), ("JSON.OBJKEYS nope $", .exact), ("JSON.OBJLEN j", .exact),
        ("JSON.OBJLEN j $", .exact), ("JSON.OBJLEN j $.tags", .exact), ("JSON.OBJLEN j .tags", .exact), ("JSON.OBJLEN nope", .exact),
        ("JSON.ARRLEN j $.tags", .exact), ("JSON.ARRLEN j .tags", .exact), ("JSON.ARRLEN j $.name", .exact), ("JSON.ARRLEN j .name", .exact),
        ("JSON.ARRLEN j", .exact), ("JSON.STRLEN j $.name", .exact), ("JSON.STRLEN j .name", .exact), ("JSON.STRLEN j $.price", .exact),
        ("JSON.STRLEN j .price", .exact), ("JSON.ARRAPPEND j $.tags '\"c\"' '\"d\"'", .exact), ("JSON.ARRAPPEND j .tags '\"e\"'", .exact),
        ("JSON.ARRAPPEND j $.name '\"c\"'", .exact), ("JSON.ARRAPPEND j .name '\"c\"'", .exact), ("JSON.ARRAPPEND j $.tags bad", .exact),
        ("JSON.NUMINCRBY j $.price 1.5", .exact), ("JSON.NUMINCRBY j .price 1", .exact), ("JSON.NUMINCRBY j $.newfield 1", .exact),
        ("JSON.NUMINCRBY j $.newfield 1.5", .exact), ("JSON.NUMINCRBY j $.name 1", .exact), ("JSON.NUMINCRBY j .name 1", .exact),
        ("JSON.NUMINCRBY j $.price abc", .exact), ("JSON.NUMINCRBY j $..count 1", .exact), ("JSON.DEBUG MEMORY nope", .exact),
        ("JSON.DEBUG MEMORY nope $", .exact), ("JSON.DEBUG FOO", .exact), ("JSON.DEBUG MEMORY j", .shape), ("JSON.DEL j $.note", .exact),
        ("JSON.DEL j .note", .exact), ("JSON.DEL j $.tags[0]", .exact), ("JSON.DEL j $..count", .exact), ("JSON.GET j", .exact),
        ("JSON.SET o $ '{\"o\":{\"z\":1,\"a\":2,\"m\":3}}'", .exact), ("JSON.DEL o $.o.z", .exact), ("JSON.GET o", .exact),
        ("JSON.SET o $.o.z 9", .exact), ("JSON.GET o", .exact), ("JSON.DEL j", .exact), ("EXISTS j", .exact), ("JSON.DEL nope", .exact),
        ("JSON.SET e $ '{\"a\":1,}'", .exact), ("JSON.SET jerr $ '{\"a\":1,}'", .exact), ("JSON.SET jerr $ '[1,2,]'", .exact), ("JSON.SET jerr $ '{\"a\" 1}'", .exact),
        ("JSON.SET jerr $ '{\"a\":1 \"b\":2}'", .exact), ("JSON.SET jerr $ '[1 2]'", .exact), ("JSON.SET jerr $ '{\"a\":1}x'", .exact),
        ("JSON.SET jerr $ '\"abc'", .exact), ("JSON.SET jerr $ '{\"a\":'", .exact), ("JSON.SET jerr $ '['", .exact), ("JSON.SET jerr $ '{'", .exact),
        ("JSON.SET jerr $ tru", .exact), ("JSON.SET jerr $ 01", .exact), ("JSON.SET jerr $ 1.", .exact), ("JSON.SET jerr $ -", .exact),
        ("JSON.SET jerr $ 1e400", .exact), ("JSON.SET e2 $ 18446744073709551615", .exact), ("JSON.GET e2", .exact),
        ("JSON.SET e2 $ 18446744073709551616", .exact), ("JSON.GET e2", .exact), ("JSON.SET e2 $ 1e2", .exact), ("JSON.GET e2", .exact),
        ("JSON.SET e2 $ 1E-7", .exact), ("JSON.GET e2", .exact), ("JSON.SET e2 $ 0.1", .exact), ("JSON.NUMINCRBY e2 $ 0.2", .exact),
        ("JSON.SET e2 $ 1e16", .exact), ("JSON.GET e2", .exact), ("JSON.SET e2 $ 0.00001", .exact), ("JSON.GET e2", .exact),
        ("JSON.SET e2 $ 0.000001", .exact), ("JSON.GET e2", .exact), ("TYPE newdoc", .exact),
        // Server
        ("CONFIG GET maxmemory", .exact), ("CONFIG GET databases maxmemory", .subset), ("CONFIG GET nope", .exact), ("CONFIG GET", .exact),
        ("CONFIG SET maxmemory abc", .exact), ("CONFIG SET databases 4", .exact), ("CONFIG SET nope 1", .exact),
        ("CONFIG SET slowlog-log-slower-than abc", .exact), ("CONFIG SET slowlog-log-slower-than -5", .exact),
        ("CONFIG SET slowlog-max-len -1", .exact), ("CONFIG SET appendonly maybe", .exact), ("CONFIG SET save \"3600 1 300\"", .exact),
        ("CONFIG SET notify-keyspace-events Z", .exact), ("CONFIG SET io-threads 2", .exact), ("CONFIG SET", .exact),
        ("CONFIG SET maxmemory", .exact), ("CONFIG SET maxmemory 1 maxmemory 2", .exact), ("CONFIG FOO", .exact), ("CONFIG REWRITE", .exact),
        ("SLOWLOG GET x", .exact), ("SLOWLOG GET -2", .exact), ("SLOWLOG", .exact), ("SLOWLOG FOO", .exact), ("SLOWLOG LEN", .kind),
        ("TIME", .shape), ("LASTSAVE", .kind), ("DEBUG SLEEP 0", .exact), ("INFO nonsense", .exact), ("COMMAND COUNT", .kind),
        ("COMMAND DOCS nope", .exact), ("COMMAND INFO get nope", .shape), ("ACL WHOAMI", .exact), ("ROLE", .exact),
        // Transactions
        ("MULTI", .exact), ("SET tx 1", .exact), ("INCR tx", .exact), ("EXEC", .exact), ("EXEC", .exact), ("DISCARD", .exact),
        ("MULTI", .exact), ("MULTI", .exact), ("FOO", .exact), ("SET tx 2", .exact), ("EXEC", .exact), ("GET tx", .exact),
        ("MULTI", .exact), ("WATCH tx", .exact), ("DISCARD", .exact), ("MULTI", .exact), ("INCR str", .exact), ("EXEC", .exact),
    ]

    /// A connection to the live server's scratch database, in a protocol.
    private static func liveConnection(_ protocolPreference: RedisProtocolPreference, database: Int) async throws -> (any RedisSession, any RedisConnection) {
        guard let uri = RedisLive.uri else { throw DatabaseError.configuration(message: "PUGGLEDB_LIVE_REDIS_URI isn't set.") }
        var (profile, password) = try RedisConnectionString.parse(uri)
        profile.protocolPreference = protocolPreference
        profile.database = database
        let session = try await RedisClientConnector(appVersion: "test")
            .connect(RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: password)))
        return (session, try await session.openConnection(database: database, on: nil, name: "sample-comparison"))
    }

    private static func run(_ connection: any RedisConnection, _ line: String) async -> RedisValue {
        let command = RedisSampleTest.command(line)
        do {
            return try await connection.pipeline([command]).first ?? .null
        } catch {
            return .simple("THROWN \(error)")
        }
    }

    /// A reply written out with its contents, for the report.
    static func render(_ value: RedisValue) -> String {
        switch value {
        case .bulk(let data): return RedisCommandLine.quote(data)
        case .simple(let text): return "+" + text
        case .error(let error): return "-" + error.message
        case .integer(let number): return ":\(number)"
        case .double(let number): return ",\(number)"
        case .null: return "nil"
        case .boolean(let flag): return flag ? "#t" : "#f"
        case .bigNumber(let digits): return "(" + digits
        case .verbatim(_, let text): return "=" + text
        case .array(let values): return "[" + values.map(render).joined(separator: ", ") + "]"
        case .set(let values): return "~[" + values.map(render).joined(separator: ", ") + "]"
        case .push(let values): return ">[" + values.map(render).joined(separator: ", ") + "]"
        case .map(let pairs): return "{" + pairs.map { render($0.key) + ": " + render($0.value) }.joined(separator: ", ") + "}"
        }
    }

    private static func sortedElements(_ value: RedisValue) -> RedisValue {
        guard let elements = value.elements else { return value }
        return .array(elements.sorted { ($0.string ?? "\($0)") < ($1.string ?? "\($1)") })
    }

    /// Whether two replies agree under a check, with a reason when they don't.
    static func agree(_ sample: RedisValue, _ real: RedisValue, _ check: Check) -> Bool {
        switch check {
        case .exact:
            return sample == real
        case .kind:
            return (sample.error == nil) == (real.error == nil)
        case .unordered:
            return sortedElements(sample) == sortedElements(real)
        case .scanComplete:
            guard let a = sample.elements, let b = real.elements, a.count == 2, b.count == 2 else { return false }
            return a[0].string == "0" && b[0].string == "0" && sortedElements(a[1]) == sortedElements(b[1])
        case .subset:
            guard let mine = sample.pairs, let theirs = real.pairs else { return sample == real }
            return mine.allSatisfy { pair in theirs.contains { $0.key == pair.key && $0.value == pair.value } }
        case .shape:
            switch (sample, real) {
            case (.integer, .integer), (.bulk, .bulk), (.simple, .simple), (.null, .null), (.double, .double): return true
            case (.array(let a), .array(let b)), (.set(let a), .set(let b)): return a.count == b.count
            case (.map(let a), .map(let b)): return a.count == b.count
            case (.error, .error): return true
            default: return false
            }
        }
    }

    private func compare(_ protocolPreference: RedisProtocolPreference) async throws {
        let database = await RedisScratchDatabases.shared.take()
        defer { Task { await RedisScratchDatabases.shared.give(database) } }
        let (session, real) = try await Self.liveConnection(protocolPreference, database: database)
        // Never FLUSHDB on a shared server: Redis 8 drops every search index when any database is flushed.
        try await RedisLive.emptyDatabase(database, of: session)
        var profile = RedisProfile()
        profile.protocolPreference = protocolPreference
        profile.database = database
        let sampleSession = try await RedisSampleConnector(server: RedisSampleServer())
            .connect(RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets()))
        let sample = try await sampleSession.openConnection(database: database, on: nil, name: "sample-comparison")
        var differences: [String] = []
        for (line, check) in Self.script {
            let mine = await Self.run(sample, line)
            let theirs = await Self.run(real, line)
            if !Self.agree(mine, theirs, check) {
                differences.append("\(line)\n  sample: \(Self.render(mine))\n  real:   \(Self.render(theirs))")
            }
        }
        try? await RedisLive.emptyDatabase(database, of: session)
        await real.close()
        await session.disconnect()
        await sampleSession.disconnect()
        let report = "\(differences.count) replies differ in \(protocolPreference):\n" + differences.joined(separator: "\n")
        #expect(differences.isEmpty, Comment(rawValue: report))
    }

    @Test("INFO has the sections and fields the overview, analysis and slow log read, as Redis 8's does: catches a metric the sample leaves out")
    func infoFields() async throws {
        let (session, real) = try await Self.liveConnection(.resp3, database: 0)
        let theirs = RedisInfo(parsing: try await real.send(RedisCommand("INFO")).string ?? "")
        await real.close()
        await session.disconnect()
        let mine = RedisInfo(parsing: RedisSampleData.makeServer().run(RedisCommand("INFO")).string ?? "")
        let fields = ["redis_version", "redis_mode", "uptime_in_seconds", "tcp_port", "connected_clients", "maxclients", "used_memory",
                      "used_memory_human", "used_memory_peak", "maxmemory", "maxmemory_policy", "mem_fragmentation_ratio", "number_of_cached_scripts",
                      "rdb_last_save_time", "rdb_changes_since_last_save", "aof_enabled", "total_connections_received", "total_commands_processed",
                      "instantaneous_ops_per_sec", "total_net_input_bytes", "total_net_output_bytes", "instantaneous_input_kbps",
                      "instantaneous_output_kbps", "expired_keys", "evicted_keys", "keyspace_hits", "keyspace_misses", "pubsub_channels",
                      "pubsub_patterns", "total_error_replies", "role", "connected_slaves", "master_repl_offset", "used_cpu_sys", "used_cpu_user",
                      "cluster_enabled"]
        for field in fields {
            #expect(theirs[field] != nil, "Redis has \(field)")
            #expect(mine[field] != nil, "the sample has \(field)")
        }
        for section in mine.sections.map(\.name) {
            #expect(theirs.section(section) != nil, "Redis has a \(section) section")
        }
    }

    @Test("COMMAND DOCS describes simple commands' arguments as Redis 8 does: catches argument trees the Workbench can't follow")
    func commandDocs() async throws {
        let (session, real) = try await Self.liveConnection(.resp3, database: 0)
        let sample = RedisSampleServer()
        let client = sample.openClient(protocolVersion: .resp3)
        for name in ["get", "hget", "llen", "scard", "zcard", "xlen", "ttl", "type", "del", "exists", "hdel", "sadd", "lpush", "hgetall", "echo"] {
            let theirs = try await real.send(RedisCommand("COMMAND", arguments: ["DOCS", RedisArgument(name)])).field(name)?.field("arguments")
            let mine = sample.run(RedisCommand("COMMAND", arguments: ["DOCS", RedisArgument(name)]), client: client).first?.field(name)?.field("arguments")
            #expect(mine == theirs, "\(name): \(mine.map(Self.render) ?? "nil") vs \(theirs.map(Self.render) ?? "nil")")
        }
        await real.close()
        await session.disconnect()
    }

    @Test("The sample answers the scripted commands exactly as Redis 8 does in RESP2: catches wrong error texts, reply shapes and edge cases")
    func resp2() async throws {
        try await compare(.resp2)
    }

    @Test("The sample answers the scripted commands exactly as Redis 8 does in RESP3: catches maps, sets, doubles and nulls in the wrong form")
    func resp3() async throws {
        try await compare(.resp3)
    }
}

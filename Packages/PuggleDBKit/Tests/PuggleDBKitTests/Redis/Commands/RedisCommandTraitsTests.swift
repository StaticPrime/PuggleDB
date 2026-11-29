import Foundation
import Testing
@testable import PuggleDBKit

/// What the Workbench knows about a command before sending it: full names, refusals, blocking waits, dangerous
/// commands, whole-server commands, reports, and the Explain and Profile rewrites.
@Suite("Redis command traits", .timeLimit(.minutes(1)))
struct RedisCommandTraitsTests {
    private func command(_ line: String) -> RedisCommand {
        RedisCommand(arguments: (try? RedisCommandLine.split(line)) ?? [])
    }

    @Test("Container commands are named with their subcommand, in capitals: catches CLIENT LIST taken for CLIENT")
    func names() {
        #expect(RedisCommandTraits.name(of: command("client list")) == "CLIENT LIST")
        #expect(RedisCommandTraits.name(of: command("config get maxmemory")) == "CONFIG GET")
        #expect(RedisCommandTraits.name(of: command("ft.config get *")) == "FT.CONFIG GET")
        #expect(RedisCommandTraits.name(of: command("set a b")) == "SET")
        #expect(RedisCommandTraits.name(of: command("CLIENT")) == "CLIENT")
        // With a catalog, the server says which commands are containers.
        let catalog = RedisCommandCatalogFixtures.redis8
        #expect(RedisCommandTraits.name(of: command("hotkeys get"), catalog: catalog) == "HOTKEYS GET")
        #expect(RedisCommandTraits.name(of: command("get key"), catalog: catalog) == "GET")
    }

    @Test("Commands a result card can’t show are refused with what to use instead", arguments: [
        ("MONITOR", RedisCommandTraits.Refusal.Reason.useProfiler),
        ("SUBSCRIBE news", .usePubSub),
        ("psubscribe news.*", .usePubSub),
        ("SSUBSCRIBE shard", .usePubSub),
        ("UNSUBSCRIBE", .usePubSub),
        ("SYNC", .replication),
        ("PSYNC ? -1", .replication),
        ("REPLCONF listening-port 6380", .replication),
        ("SCRIPT DEBUG YES", .scriptDebugger),
        ("RESET", .connectionState),
        ("QUIT", .connectionState),
        ("CLIENT REPLY OFF", .connectionState),
        ("client reply skip", .connectionState),
        ("HELLO 3", .connectionState),
    ])
    func refusals(_ line: String, _ reason: RedisCommandTraits.Refusal.Reason) {
        let refusal = RedisCommandTraits.refusal(for: command(line), protocolVersion: .resp2)
        #expect(refusal?.reason == reason)
        #expect(refusal?.message.hasSuffix(".") == true)
    }

    @Test("Ordinary commands, SELECT, MULTI, blocking pops and HELLO for the connection’s own protocol are allowed: catches SELECT or blocking commands refused out of habit", arguments: [
        "SELECT 2", "MULTI", "EXEC", "BLPOP list 5", "XREAD STREAMS s 0", "CLIENT REPLY ON", "HELLO", "HELLO 2", "SCRIPT LOAD x", "GET a",
    ])
    func allowed(_ line: String) {
        #expect(RedisCommandTraits.refusal(for: command(line), protocolVersion: .resp2) == nil)
    }

    @Test("Blocking commands wait for their own timeout, read from where each command keeps it", arguments: [
        ("BLPOP a b 5", RedisCommandTraits.BlockingWait?.some(.seconds(5))),
        ("BRPOP a 0.5", .seconds(0.5)),
        ("BLPOP a 0", .forever),
        ("BRPOPLPUSH a b 3", .seconds(3)),
        ("BLMOVE a b LEFT RIGHT 2", .seconds(2)),
        ("BZPOPMIN z 1", .seconds(1)),
        ("BLMPOP 4 2 a b LEFT COUNT 3", .seconds(4)),
        ("BZMPOP 0 1 z MIN", .forever),
        ("XREAD COUNT 2 BLOCK 1500 STREAMS s $", .seconds(1.5)),
        ("XREADGROUP GROUP g c BLOCK 0 STREAMS s >", .forever),
        ("XREAD STREAMS s 0", nil),
        ("WAIT 1 250", .seconds(0.25)),
        ("WAITAOF 1 0 2000", .seconds(2)),
        ("DEBUG SLEEP 2", .seconds(2)),
        ("GET a", nil),
    ])
    func blocking(_ line: String, _ wait: RedisCommandTraits.BlockingWait?) {
        #expect(RedisCommandTraits.blockingWait(command(line)) == wait)
    }

    @Test("Dangerous commands match by full name or by container, and are listed once each: catches CONFIG SET slipping past a CONFIG entry")
    func dangerous() {
        let dangerous: Set<String> = ["CONFIG", "CLIENT KILL", "FLUSHALL", "KEYS"]
        #expect(RedisCommandTraits.isDangerous(command("config set maxmemory 1"), in: dangerous))
        #expect(RedisCommandTraits.isDangerous(command("client kill id 3"), in: dangerous))
        #expect(!RedisCommandTraits.isDangerous(command("client list"), in: dangerous))
        let found = RedisCommandTraits.dangerousCommands(in: [command("KEYS *"), command("GET a"), command("keys user:*"), command("FLUSHALL")],
                                                         dangerous: dangerous)
        #expect(found == ["KEYS", "FLUSHALL"])
        #expect(RedisCommandTraits.builtInDangerousCommands.isSuperset(of: ["FLUSHALL", "FLUSHDB", "KEYS", "CONFIG", "DEBUG", "SHUTDOWN"]))
    }

    @Test("The dangerous list comes from ACL CAT dangerous on Redis 6 and later, subcommands written with spaces: catches the production guard doing nothing")
    func dangerousFromServer() async {
        let session = ScriptedRedisSession(replies: ["ACL CAT dangerous": .array([.simple("keys"), .simple("client|kill"), .simple("flushdb")])])
        let names = await RedisCommandTraits.dangerousCommands(using: session.runner(database: 0), server: .scripted())
        #expect(names == ["KEYS", "CLIENT KILL", "FLUSHDB"])
        // Redis 5 has no ACL CAT; a refused ACL CAT falls back too.
        let old = await RedisCommandTraits.dangerousCommands(using: session.runner(database: 0), server: .scripted(version: RedisVersion(5, 0, 14)))
        #expect(old == RedisCommandTraits.builtInDangerousCommands)
        let refused = ScriptedRedisSession(replies: [:])
        let fallback = await RedisCommandTraits.dangerousCommands(using: refused.runner(database: 0), server: .scripted())
        #expect(fallback == RedisCommandTraits.builtInDangerousCommands)
        #expect(session.sentLines == ["ACL CAT dangerous"])
    }

    @Test("Whole-server commands are known, and the server’s request-policy tips add more: catches KEYS sent to one primary of a cluster", arguments: [
        ("KEYS *", true), ("DBSIZE", true), ("INFO keyspace", true), ("SCAN 0", true), ("FLUSHDB", true), ("FLUSHALL ASYNC", true),
        ("CONFIG GET maxmemory", true), ("SLOWLOG GET 10", true), ("FT._LIST", true), ("CLIENT LIST", true), ("GET a", false),
        ("CLIENT KILL ID 1", false), ("DEL a b", false),
    ])
    func serverWide(_ line: String, _ expected: Bool) {
        #expect(RedisCommandTraits.runsOnEveryPrimary(command(line)) == expected)
    }

    @Test("A catalog’s tips mark commands the built-in list doesn’t know: catches new whole-server commands missed")
    func serverWideFromTips() {
        let catalog = RedisCommandCatalogFixtures.redis8
        #expect(RedisCommandTraits.runsOnEveryPrimary(command("MEMORY STATS"), catalog: catalog))
        #expect(RedisCommandTraits.runsOnEveryPrimary(command("ACL SETUSER pug on"), catalog: catalog))
        #expect(!RedisCommandTraits.runsOnEveryPrimary(command("ACL WHOAMI"), catalog: catalog))
    }

    @Test("Transactions start with MULTI and end with EXEC or DISCARD")
    func transactions() {
        #expect(RedisCommandTraits.transactionChange(command("multi")) == true)
        #expect(RedisCommandTraits.transactionChange(command("EXEC")) == false)
        #expect(RedisCommandTraits.transactionChange(command("DISCARD")) == false)
        #expect(RedisCommandTraits.transactionChange(command("WATCH a")) == nil)
    }

    @Test("Explain keeps the index and query whole and takes PARAMS and DIALECT: catches a quoted index name split on its space")
    func explain() {
        let search = command(#"FT.SEARCH "my idx" "@name:(pug) => [KNN 2 @v $blob]" LIMIT 0 10 PARAMS 2 blob xyz DIALECT 2 RETURN 1 name"#)
        let explain = RedisCommandTraits.explainCommand(for: search)
        #expect(explain?.description == #"FT.EXPLAIN "my idx" "@name:(pug) => [KNN 2 @v $blob]" PARAMS 2 blob xyz DIALECT 2"#)
        #expect(RedisCommandTraits.explainCommand(for: command("GET a")) == nil)
        #expect(RedisCommandTraits.explainCommand(for: command("FT.SEARCH idx")) == nil)
    }

    @Test("Profile wraps the command as FT.PROFILE index SEARCH or AGGREGATE QUERY with the rest as it was: catches the query’s options dropped")
    func profile() {
        let search = command(#"FT.SEARCH "my idx" "@name:pug" LIMIT 0 10"#)
        #expect(RedisCommandTraits.profileCommand(for: search)?.description == #"FT.PROFILE "my idx" SEARCH QUERY @name:pug LIMIT 0 10"#)
        let aggregate = command("FT.AGGREGATE idx * GROUPBY 1 @city")
        #expect(RedisCommandTraits.profileCommand(for: aggregate, limited: true)?.description == "FT.PROFILE idx AGGREGATE LIMITED QUERY * GROUPBY 1 @city")
        #expect(RedisCommandTraits.profileCommand(for: command("FT.INFO idx")) == nil)
    }
}

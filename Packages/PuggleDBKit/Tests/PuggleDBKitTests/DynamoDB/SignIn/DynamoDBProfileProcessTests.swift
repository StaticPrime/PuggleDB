import Foundation
import Testing
@testable import PuggleDBKit

/// AWS profiles that get their keys by running a program (`credential_process`) or take on their role with a web
/// identity token kept in a file (`web_identity_token_file`), on DynamoDB connections, as AWS's own tools read them.
/// The programs are small shell scripts written into a temporary AWS folder for each test; nothing else is run, and
/// AWS STS is a scripted endpoint on 127.0.0.1. Amazon Redshift's profiles still refuse both, with the sentences its
/// own tests check.
@Suite("DynamoDB AWS profiles: credential_process and web identity tokens", .timeLimit(.minutes(1)))
struct DynamoDBProfileProcessTests {
    typealias Support = DynamoDBSignInTestSupport
    typealias Folder = DynamoDBAWSProfileSignInTests

    /// A script that writes AWS's Version 1 JSON with keys numbered by how often it has run (`runs` in its folder),
    /// expiring at its first argument, and keeps its arguments a line each in `args` and the AWS folder's environment in
    /// `environment`.
    static let keysScript = """
        #!/bin/sh
        dir=$(dirname "$0")
        n=$(( $(cat "$dir/runs" 2>/dev/null || echo 0) + 1 ))
        echo "$n" > "$dir/runs"
        printf '%s\\n' "$@" > "$dir/args"
        printf '%s\\n' "$HOME" "$AWS_CONFIG_FILE" "$AWS_SHARED_CREDENTIALS_FILE" > "$dir/environment"
        printf '{"Version": 1, "AccessKeyId": "ASIAPROCESSKEY%06d", "SecretAccessKey": "process-secret", "SessionToken": "process-token", "Expiration": "%s", "AccountId": "123456789012"}' "$n" "$1"
        """

    /// Writes `text` as an executable script named `name` in `folder`.
    static func script(_ text: String, named name: String, in folder: URL) throws -> URL {
        let url = folder.appending(path: name, directoryHint: .notDirectory)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// A resolver for `folder` with DynamoDB's options, its own key cache, and `process`.
    static func resolver(_ folder: AWSProfileFolder, process: AWSCredentialProcess = AWSCredentialProcess()) async throws -> AWSProfileResolver {
        var resolver = AWSProfileResolver(config: try await AWSSharedConfig.read(folder), files: folder, environment: [:], http: RedshiftSignInTestSupport.aws,
                                          keyCache: AWSKeyCache())
        resolver.options = DynamoDBSignInFlow.profilePlanOptions(mfaCodes: DynamoDBSignInTestPerson.planningOnly, process: process)
        return resolver
    }

    /// How often the script in `folder` has run.
    static func runs(in folder: URL) -> Int {
        (try? String(contentsOf: folder.appending(path: "runs"), encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
    }

    @Test("A command is split into words as a shell splits them, without a shell: quotes, backslashes and words made of several parts; an unclosed quote, a backslash at the end and no program get sentences")
    func words() throws {
        func words(_ command: String) throws -> [String] { try AWSCredentialProcess.words(of: command, profile: "p") }
        #expect(try words("aws  configure\texport-credentials --profile dev") == ["aws", "configure", "export-credentials", "--profile", "dev"])
        #expect(try words(#"'/Users/me/My Tools/keys' "two words" back\ slash"#) == ["/Users/me/My Tools/keys", "two words", "back slash"])
        #expect(try words(#""a\"b\\c\d" 'it''s' x"y"'z'"#) == [#"a"b\c\d"#, "its", "xyz"])
        #expect(try words("get-keys '' $HOME ~ #note") == ["get-keys", "", "$HOME", "~", "#note"])
        for (command, sentence) in [("get-keys 'open", "a quote that isn’t closed"), (#"get-keys "open"#, "a quote that isn’t closed"),
                                    (#"get-keys \"#, "ends with a backslash"), ("   ", "no program in it"), ("'' x", "no program in it")] {
            do {
                _ = try words(command)
                Issue.record("“\(command)” was split")
            } catch {
                #expect(error.localizedDescription.contains(sentence), "\(command)")
            }
        }
    }

    @Test("A profile's credential_process runs its program with the arguments as written, without a shell, with the person's home and the AWS folder's files in its environment, and its keys sign; they're kept until five minutes before their Expiration, then the program runs again: catches the command run through a shell, split on every space, run for every request, or looking for profiles in the app's container")
    func credentialProcess() async throws {
        try await Folder.withFolder(config: "") { folder, url in
            _ = try Self.script(Self.keysScript, named: "get keys.sh", in: url)
            let inAnHour = AWSTimestamp.text(Date().addingTimeInterval(3600))
            let config = """
                [profile process]
                credential_process = "\(url.path)/get keys.sh" \(inAnHour) 'two words' back\\ slash
                region = us-west-2
                """
            try Data(config.utf8).write(to: url.appending(path: "config"))
            let provider = try await Support.provider(Support.context(Support.profile(.profile(name: "process")), files: folder))
            let keys = try await provider.current()
            #expect(keys.credentials.accessKeyID == "ASIAPROCESSKEY000001" && keys.credentials.secretAccessKey == "process-secret")
            #expect(keys.credentials.sessionToken == "process-token" && keys.account == "123456789012")
            #expect(abs(keys.expiration.timeIntervalSince(try #require(AWSTimestamp.date(inAnHour)))) < 1)
            let arguments = try String(contentsOf: url.appending(path: "args"), encoding: .utf8)
            #expect(arguments == "\(inAnHour)\ntwo words\nback slash\n")
            // The person's home and the AWS folder's files, so AWS's command line run for a profile reads the same profiles.
            let environment = try String(contentsOf: url.appending(path: "environment"), encoding: .utf8)
            #expect(environment == [AWSProfileFolder.homeFolder, folder.url.appending(path: "config").path,
                                    folder.url.appending(path: "credentials").path].map { $0 + "\n" }.joined())
            #expect(try await provider.credentials().accessKeyID == "ASIAPROCESSKEY000001")
            #expect(Self.runs(in: url) == 1)

            // Keys that end within five minutes are fetched again before they do.
            let soon = AWSTimestamp.text(Date().addingTimeInterval(120))
            try Data("[profile soon]\ncredential_process = \"\(url.path)/get keys.sh\" \(soon)\n".utf8).write(to: url.appending(path: "config"))
            let resolver = try await Self.resolver(folder)
            #expect(try await resolver.keys(ofProfile: "soon", region: "us-east-1").credentials.accessKeyID == "ASIAPROCESSKEY000002")
            #expect(try await resolver.keys(ofProfile: "soon", region: "us-east-1").credentials.accessKeyID == "ASIAPROCESSKEY000003")
            #expect(Self.runs(in: url) == 3)
            #expect(try resolver.plan(ofProfile: "soon").givesRoleKeys == false)
        }
    }

    @Test("A credential_process that fails, writes something else, runs too long or can't be found gets a sentence naming the profile, the program and what went wrong, with the program's own words: catches a failed program read as no keys, or a hung one holding the connection")
    func processProblems() async throws {
        try await Folder.withFolder(config: "") { folder, url in
            let failing = try Self.script("#!/bin/sh\necho 'starting' >&2\necho 'no keys for profile dev' >&2\nexit 3\n", named: "fail.sh", in: url)
            let version = try Self.script(#"#!/bin/sh"# + "\nprintf '{\"Version\": 2, \"AccessKeyId\": \"A\", \"SecretAccessKey\": \"S\"}'\n", named: "v2.sh", in: url)
            let text = try Self.script("#!/bin/sh\necho 'AKIA… and its secret'\n", named: "text.sh", in: url)
            let noSecret = try Self.script("#!/bin/sh\nprintf '{\"Version\": 1, \"AccessKeyId\": \"A\"}'\n", named: "nosecret.sh", in: url)
            let expired = try Self.script("#!/bin/sh\nprintf '{\"Version\": 1, \"AccessKeyId\": \"A\", \"SecretAccessKey\": \"S\", \"Expiration\": \"2020-01-01T00:00:00Z\"}'\n",
                                          named: "expired.sh", in: url)
            let config = """
                [profile failing]
                credential_process = \(failing.path)
                [profile version]
                credential_process = \(version.path)
                [profile text]
                credential_process = \(text.path)
                [profile nosecret]
                credential_process = \(noSecret.path)
                [profile expired]
                credential_process = \(expired.path)
                [profile slow]
                credential_process = /bin/sleep 20
                [profile missing]
                credential_process = puggledb-no-such-program --profile dev
                [profile nowhere]
                credential_process = \(url.path)/no-such-program
                """
            try Data(config.utf8).write(to: url.appending(path: "config"))
            // The programs that end by themselves have room to: on a busy Mac /bin/sh has taken longer than 300 ms just to
            // start. Only the one that never ends meets the short time limit.
            let resolver = try await Self.resolver(folder, process: AWSCredentialProcess(timeLimit: .seconds(30), environment: ["PATH": "/usr/bin:/bin"]))
            let hurried = try await Self.resolver(folder, process: AWSCredentialProcess(timeLimit: .milliseconds(300), environment: ["PATH": "/usr/bin:/bin"]))
            func sentence(_ profile: String, hurrying: Bool = false) async -> String {
                do {
                    _ = try await (hurrying ? hurried : resolver).keys(ofProfile: profile, region: "us-east-1")
                    return "no error"
                } catch {
                    return error.localizedDescription
                }
            }
            #expect(await sentence("failing") == "The AWS profile “failing” runs “\(failing.path)” for its keys (credential_process), and it failed "
                + "(exit status 3): starting no keys for profile dev.")
            #expect(await sentence("version").hasSuffix("and its JSON is Version 2. PuggleDB reads Version 1."))
            #expect(await sentence("text").contains("and what it wrote isn’t the JSON AWS’s tools read"))
            #expect(await sentence("nosecret").hasSuffix("and its JSON has no SecretAccessKey."))
            #expect(await sentence("expired").hasSuffix("and the keys it gave expired at 2020-01-01T00:00:00Z."))
            let started = Date()
            #expect(await sentence("slow", hurrying: true) == "The AWS profile “slow” runs “/bin/sleep” for its keys (credential_process), and it didn’t finish within "
                + "1 second, so PuggleDB stopped it. A program that asks for something in Terminal can’t be answered from PuggleDB.")
            #expect(Date().timeIntervalSince(started) < 10)
            #expect(await sentence("missing") == "PuggleDB didn’t find the program “puggledb-no-such-program”, which the AWS profile “missing” runs for "
                + "its keys (credential_process), in /usr/bin and /bin (PATH). Give the program’s whole path in the profile.")
            #expect(await sentence("nowhere").contains("PuggleDB couldn’t find the program “\(url.path)/no-such-program”"))
        }
    }

    @Test("Cancelling a sign-in stops its credential_process at once: catches a program left running after the person cancelled")
    func processCancelled() async throws {
        try await Folder.withFolder(config: "[profile slow]\ncredential_process = /bin/sleep 30\n") { folder, _ in
            let resolver = try await Self.resolver(folder)
            let started = Date()
            let task = Task { try await resolver.keys(ofProfile: "slow", region: "us-east-1") }
            try await Task.sleep(for: .milliseconds(200))
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(Date().timeIntervalSince(started) < 10)
        }
    }

    @Test("A profile with role_arn and web_identity_token_file takes on the role with AssumeRoleWithWebIdentity, unsigned, with the file's token and role_session_name, reading the file again when the keys are fetched again; with a source_profile the source's keys take it on instead: catches the token file left unread or the wrong way chosen")
    func webIdentity() async throws {
        try await Folder.withFolder(config: "") { folder, url in
            let tokenFile = url.appending(path: "token")
            try Data("first-token\n".utf8).write(to: tokenFile)
            let config = """
                [profile web]
                role_arn = \(Support.analystARN)
                web_identity_token_file = \(tokenFile.path)
                role_session_name = pug-session
                [profile sourced]
                role_arn = \(Support.analystARN)
                web_identity_token_file = \(tokenFile.path)
                source_profile = base
                """
            try Data(config.utf8).write(to: url.appending(path: "config"))
            try await ScriptedAWSEndpoint.with(credentials: Support.taken, { call in RedshiftSignInTestSupport.assumed(call.action) }) { endpoint in
                let provider = try await Support.provider(Support.context(Support.profile(.profile(name: "web")), files: folder))
                let keys = try await provider.current()
                #expect(keys.credentials.accessKeyID == Support.roleKeys.accessKeyID && keys.account == "123456789012")
                let call = try #require(endpoint.calls.first)
                #expect(call.action == "AssumeRoleWithWebIdentity" && !call.isSigned)
                #expect(call.form["RoleArn"] == Support.analystARN && call.form["RoleSessionName"] == "pug-session")
                #expect(call.form["WebIdentityToken"] == "first-token")

                try Data("second-token".utf8).write(to: tokenFile)
                let resolver = try await Self.resolver(folder)
                _ = try await resolver.keys(ofProfile: "web", region: "us-east-1")
                #expect(endpoint.calls.last?.form["WebIdentityToken"] == "second-token")
                #expect(try resolver.plan(ofProfile: "web").givesRoleKeys)

                _ = try await resolver.keys(ofProfile: "sourced", region: "us-east-1")
                #expect(endpoint.calls.last?.action == "AssumeRole" && endpoint.calls.last?.accessKeyID == Support.keys.accessKeyID)
            }
        }
    }

    @Test("A web identity profile without role_arn, or whose token file is missing or empty, gets a sentence naming the file: catches an empty token sent to AWS STS")
    func webIdentityProblems() async throws {
        try await Folder.withFolder(config: "") { folder, url in
            try Data().write(to: url.appending(path: "empty-token"))
            let config = """
                [profile norole]
                web_identity_token_file = \(url.path)/token
                [profile missing]
                role_arn = \(Support.analystARN)
                web_identity_token_file = \(url.path)/no-token
                [profile empty]
                role_arn = \(Support.analystARN)
                web_identity_token_file = \(url.path)/empty-token
                """
            try Data(config.utf8).write(to: url.appending(path: "config"))
            let resolver = try await Self.resolver(folder)
            #expect(throws: DatabaseError.self) { try resolver.plan(ofProfile: "norole") }
            #expect((try? resolver.plan(ofProfile: "missing")) != nil)
            for (profile, sentence) in [("norole", "has a web identity token file (web_identity_token_file) but no role to take on with it"),
                                        ("missing", "There’s no web identity token file at “\(url.path)/no-token”"),
                                        ("empty", "The web identity token file “\(url.path)/empty-token” of the AWS profile “empty” is empty.")] {
                do {
                    _ = try await resolver.keys(ofProfile: profile, region: "us-east-1")
                    Issue.record("\(profile) gave keys")
                } catch {
                    #expect(error.localizedDescription.contains(sentence), "\(profile): \(error.localizedDescription)")
                }
            }
        }
    }

    @Test("The editor's check of a profile agrees with signing in: profiles with mfa_serial, credential_process or a web identity token file have no problem, while Amazon Redshift's check still refuses the last two: catches the editor warning about a profile that works")
    func editorCheck() async throws {
        let config = """
            [profile mfa]
            role_arn = \(Support.analystARN)
            source_profile = base
            mfa_serial = \(Support.mfaSerial)
            [profile process]
            credential_process = /usr/bin/true
            [profile web]
            role_arn = \(Support.analystARN)
            web_identity_token_file = /tmp/token
            """
        try await Folder.withFolder(config: config) { folder, _ in
            for name in ["mfa", "process", "web"] {
                #expect(await DynamoDBSignIn.profileProblem(named: name, in: folder, deployment: .aws) == nil, "\(name)")
            }
            #expect(await DynamoDBSignIn.profileProblem(named: "process", in: folder, deployment: .local) == DynamoDBSignIn.localSignInRefused)
            #expect(await RedshiftAWSSettings.profileProblem(named: "process", in: folder)?.contains("(credential_process)") == true)
            #expect(await RedshiftAWSSettings.profileProblem(named: "web", in: folder)?.contains("(web_identity_token_file)") == true)
        }
    }
}

extension DynamoDBSignInTestPerson {
    /// An MFA code source for planning only, which nothing asks.
    static let planningOnly: any AWSMFACodeSource = DynamoDBMFACodes(interaction: nil,
                                                                    subject: DynamoDBSignInSubject(connectionID: ConnectionProfile.ID(UUID()), connectionName: "",
                                                                                                   server: ""))
}

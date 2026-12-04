import CryptoKit
import Foundation
import Security
import Testing
@testable import PuggleDBKit

/// The Amazon RDS root certificate authorities built into PuggleDB, checked one by one against what was read from AWS’s
/// global bundle when they were built in: each root’s subject, expiry date and SHA-256 fingerprint, its key, and that
/// it’s a valid self-signed trust anchor today.
@Suite("Aurora certificates", .timeLimit(.minutes(1)))
struct AmazonRDSCertificatesTests {
    /// Each root’s common name, its notAfter (UTC) and the SHA-256 of its DER, as read from
    /// https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem on 2026-12-01, when each was also verified as
    /// self-signed.
    static let expected: [(name: String, notAfter: String, sha256: String)] = [
        ("Amazon RDS af-south-1 Root CA RSA2048 G1", "2061-05-19T20:24:16Z", "93e1ba1b78cc87bd5418456a356dab93868592d2676591be88dfdddce9f0e7a1"),
        ("Amazon RDS af-south-1 Root CA RSA4096 G1", "2121-05-19T20:28:43Z", "3c82c0d1b0fab07a7a30abccc30725f0426f2a7c011f369896b86427bf983a1b"),
        ("Amazon RDS af-south-1 Root CA ECC384 G1", "2121-05-19T20:35:16Z", "3f080199196980898679820cdaef05641ab38d7da88b5a8a4b43f516047a4670"),
        ("Amazon RDS ap-east-1 Root CA RSA2048 G1", "2061-05-25T22:30:33Z", "f847fd24500e9f8e64e9171c864c8260d121b2f2829fa7fc8c5c1cf8178bc0c8"),
        ("Amazon RDS ap-east-1 Root CA RSA4096 G1", "2121-05-25T22:34:51Z", "bf81762487be91062cdc35cd7dd519870e5d767d23488d13c6a66b7f77e114bd"),
        ("Amazon RDS ap-east-1 Root CA ECC384 G1", "2121-05-25T22:45:11Z", "d3b2fb714fae16dbb0b2bc48884885570188e594cd227afd481372bc4f21d163"),
        ("Amazon RDS ap-east-2 Root CA RSA2048 G1", "2065-02-01T01:10:21Z", "6f53918dfdfaf97fbdd35bc7658bc14bdee59e736a4aee8b50f76c6e0529ffc1"),
        ("Amazon RDS ap-east-2 Root CA RSA4096 G1", "2125-02-01T01:10:26Z", "2ad0829681fe8322b52436ead477770f189cbc31d4964104e4f877ba67044d67"),
        ("Amazon RDS ap-east-2 Root CA ECC384 G1", "2125-02-01T01:10:31Z", "b74aca1d89ecf15b08b13d485adabaf604eeb1ac03160abbdd4aecd61bc54506"),
        ("Amazon RDS ap-northeast-1 Root CA RSA2048 G1", "2061-05-25T22:54:58Z", "08544470dfa4c9dc25c481a8908d2958f90b9c1d23f275696f341d71f2f1539e"),
        ("Amazon RDS ap-northeast-1 Root CA RSA4096 G1", "2121-05-25T22:59:10Z", "dc4bd074909909f9e5288408f2a148261aa506711307ae0a6561df152e07e04c"),
        ("Amazon RDS ap-northeast-1 Root CA ECC384 G1", "2121-05-25T23:03:16Z", "1cb5dcfb2e4db29fdb966e31c5da9f620bf06a10f5880205131a0e6a5bdf80d7"),
        ("Amazon RDS ap-northeast-2 Root CA RSA2048 G1", "2061-05-20T17:28:41Z", "e8de13bf9665ba1a2967008028ffe4f9b4f0a6def6e3caf76e0d496cd6facffc"),
        ("Amazon RDS ap-northeast-2 Root CA RSA4096 G1", "2121-05-20T17:33:23Z", "00ff49c08b7d5dc53328784986580948d06ee9b2f0f1e6b6eae70ccdedf5f757"),
        ("Amazon RDS ap-northeast-2 Root CA ECC384 G1", "2121-05-20T17:38:26Z", "f47a584f42f3d9fd1e0f8908ae65a67ec7cc50340a616871563bde5d889a9cc0"),
        ("Amazon RDS ap-northeast-3 Root CA RSA2048 G1", "2061-05-24T21:23:16Z", "43551a53a5197322e6aa5e120e2c59e308b8371af74ce8367769820ad00908c8"),
        ("Amazon RDS ap-northeast-3 Root CA RSA4096 G1", "2121-05-24T21:28:03Z", "22c209007e2f6c000e7661563393132370933159e78ff1ecaa2b761014e2f80b"),
        ("Amazon RDS ap-northeast-3 Root CA ECC384 G1", "2121-05-24T21:32:17Z", "ef0179e8f0f069eaaac6d3cb1b4ea4ad12c0db139dc24dd88892d884be348da6"),
        ("Amazon RDS ap-south-1 Root CA RSA2048 G1", "2061-05-19T18:40:34Z", "ff6a599c9e966b146a57725e1d9a19c72f5f08407f0a2d3350aa9ae9212339b8"),
        ("Amazon RDS ap-south-1 Root CA RSA4096 G1", "2121-05-19T18:45:20Z", "27111555461f373d983c7911a3406cf532e0b5d3929b9175a54e400e442ef557"),
        ("Amazon RDS ap-south-1 Root CA ECC384 G1", "2121-05-19T18:50:59Z", "333de57f904b25d90b1ea19730ab91c495adbaf1480b0f2bbaf17d2e21af52bf"),
        ("Amazon RDS ap-south-2 Root CA RSA2048 G1", "2062-06-06T22:42:22Z", "3a730d2458c61f7211ac674aaf798eaae0c65edd8f5b0f410d0d4c5223482bf9"),
        ("Amazon RDS ap-south-2 Root CA RSA4096 G1", "2122-06-06T22:48:18Z", "e841e076fcd83fdf6daea1bfcfb553c99a4197988cb35ebfaf71993e49a92ede"),
        ("Amazon RDS ap-south-2 Root CA ECC384 G1", "2122-06-06T22:54:42Z", "dbfe752e9b5bd14c968f1655a34570505d2476f5b6151523ca70d792c2a79c14"),
        ("Amazon RDS ap-southeast-1 Root CA RSA2048 G1", "2061-05-21T22:39:39Z", "2994dd350da7fc30a1c9a95303773f3f381ba92af9805e4947d6f9963b770b80"),
        ("Amazon RDS ap-southeast-1 Root CA RSA4096 G1", "2121-05-21T22:45:05Z", "579e3ea1325bfc49cfdf6a934b3f8f1228e1e0d4b8e6ae34e7d22dda2c2b7bbd"),
        ("Amazon RDS ap-southeast-1 Root CA ECC384 G1", "2121-05-21T22:50:01Z", "712a2eaa456b3d16cb6fb20a786b5958d91270e100430c091264d7f456f2a0e3"),
        ("Amazon RDS ap-southeast-2 Root CA RSA2048 G1", "2061-05-24T21:42:33Z", "742db53f2f8970ec4c7801784763c519d5485b197023ec4bb55526125469654a"),
        ("Amazon RDS ap-southeast-2 Root CA RSA4096 G1", "2121-05-24T21:46:18Z", "8bde3d208554fb7409da40771c9c6684881daacce02c2d40be75d28de45c5231"),
        ("Amazon RDS ap-southeast-2 Root CA ECC384 G1", "2121-05-24T21:50:15Z", "02a28548ccc140000e50911afa4677850ac93635e20ad76f822d91f50324e853"),
        ("Amazon RDS ap-southeast-3 Root CA RSA2048 G1", "2061-06-10T19:19:07Z", "533849068049dbb282750393e71646cef9e20256fe2ed59211bfe4b79edf91e8"),
        ("Amazon RDS ap-southeast-3 Root CA RSA4096 G1", "2121-06-11T01:08:36Z", "11bedbb33c2d1dfc28b75029441e8f6c845330a40372b117b7cdc0946f5c748d"),
        ("Amazon RDS ap-southeast-3 Root CA ECC384 G1", "2121-06-11T01:12:43Z", "cba9effcc625b81c17084e7ab3bc8ad10ac3cf2c370a062dc2b759cc4c5cb4c6"),
        ("Amazon RDS ap-southeast-4 Root CA RSA2048 G1", "2062-05-25T17:49:16Z", "8876f8a284859d9048d41b0cf8b1724bf4a8a7fe4ecf7e9cbb28481c28698741"),
        ("Amazon RDS ap-southeast-4 Root CA RSA4096 G1", "2122-05-25T17:54:59Z", "ed0b9b254182e524aa4091d41e94d7a6ecaec07811c8c7ac914e942591cedad9"),
        ("Amazon RDS ap-southeast-4 Root CA ECC384 G1", "2122-05-25T17:58:33Z", "53e0148366019592ecca4fcf8098f7619e94279120080fa3df0847bf261c65d3"),
        ("Amazon RDS ap-southeast-5 Root CA RSA2048 G1", "2064-05-15T22:50:37Z", "4f8f74669b3a73ea788bbbca16ca5a20c573cd7e4a9515eb46b85ee70d3ff78b"),
        ("Amazon RDS ap-southeast-5 Root CA RSA4096 G1", "2124-05-15T22:50:41Z", "48f84bdb4e595659e203ea6ab6502c3860a63eda5d879e14131633abc2d7d34d"),
        ("Amazon RDS ap-southeast-5 Root CA ECC384 G1", "2124-05-15T22:50:46Z", "2a9df2f7fbdb5d6d2437b21088354cd9129107939ffbf38311f76c60f42e064c"),
        ("Amazon RDS ap-southeast-6 Root CA RSA2048 G1", "2065-05-20T02:43:57Z", "68c0d08a62ba7d49804172edfec706b9932e3383e52002aa859e28b7790f6f2b"),
        ("Amazon RDS ap-southeast-6 Root CA RSA4096 G1", "2125-05-20T02:44:02Z", "aa21c940d548f453dfaa6f547e7f6f6c0d0b0148952fbf58f5eb6a063507056d"),
        ("Amazon RDS ap-southeast-6 Root CA ECC384 G1", "2125-05-20T02:44:07Z", "88ebec2497b584a971daddefd96f265b6774dfb6877841fe0024b8762d93a200"),
        ("Amazon RDS ap-southeast-7 Root CA RSA2048 G1", "2064-09-12T16:54:31Z", "45d6f57f10d069738a46ca26d3ef4fc705963e0f3694506e7a2c1bee66c69dc7"),
        ("Amazon RDS ap-southeast-7 Root CA RSA4096 G1", "2124-09-12T16:54:36Z", "4ce1f223eab751a1b7d3765776aaeeda9ddccfb13bf469cb2e09f9eb8453541c"),
        ("Amazon RDS ap-southeast-7 Root CA ECC384 G1", "2124-09-12T16:54:40Z", "feb47d55c0044354022b2c82aed428073a3fad54cc6cdd700b52caba2eac8a1c"),
        ("Amazon RDS ca-central-1 Root CA RSA2048 G1", "2061-05-21T23:02:35Z", "205403dc9e903714227f035610c9918fd3f603d82deb5b3dfc728079c1a2c778"),
        ("Amazon RDS ca-central-1 Root CA RSA4096 G1", "2121-05-21T23:08:53Z", "09b798b9d54c2acf8ab964dfb0b97bb9edb39d7a873f9ed532eb08340b5bdb54"),
        ("Amazon RDS ca-central-1 Root CA ECC384 G1", "2121-05-21T23:13:09Z", "d2267e8646f81299adfb79e774447c31fb4ccc6506c4631f5aa40ee195233517"),
        ("Amazon RDS ca-west-1 Root CA RSA2048 G1", "2063-09-13T21:21:33Z", "96b9d270ef5c0ae6eae5623663f18fcc25728d0b6d59edafec9b5b9d77bf812c"),
        ("Amazon RDS ca-west-1 Root CA RSA4096 G1", "2123-09-19T23:01:39Z", "af67d77f5c3bffb4515f45f751403d00da5b8e83a7119d240aa3b9ce6d8d89d4"),
        ("Amazon RDS ca-west-1 Root CA ECC384 G1", "2123-09-19T23:11:43Z", "d14f3c348e093daffecf926be03c83625ae1ce882014a931ba064f522590d7b2"),
        ("Amazon RDS eu-central-1 Root CA RSA2048 G1", "2061-05-21T23:23:47Z", "3d8b08a7390c9b10d190a6b349d703ae00bae46583643319c7faccf3e5dc4a8b"),
        ("Amazon RDS eu-central-1 Root CA RSA4096 G1", "2121-05-21T23:28:26Z", "3111f322e448c26ea2722c02e29714dace16d5c39336cdf6dfbffbc0368d5332"),
        ("Amazon RDS eu-central-1 Root CA ECC384 G1", "2121-05-21T23:33:24Z", "ae697d082ee1862f711ecae3893c3c613b7315d020f74674051534a5b166d47b"),
        ("Amazon RDS eu-central-2 Root CA RSA2048 G1", "2062-06-06T22:17:05Z", "97477e83609fc31e6312009830b36faeec32ad317f91531a21ace6448b6416c6"),
        ("Amazon RDS eu-central-2 Root CA RSA4096 G1", "2122-06-06T22:25:23Z", "969ed937f0f63f9fa703bea5089d2b3ea0164f32d843d26b2edd74f07b44df28"),
        ("Amazon RDS eu-central-2 Root CA ECC384 G1", "2122-06-06T22:29:17Z", "896ef0d9c66ac5ac46e12bcd8f44dc2065b9006983b8b3c3203a4ab951f63368"),
        ("Amazon RDS eu-north-1 Root CA RSA2048 G1", "2061-05-24T21:59:21Z", "4a3e1f8cd4ccfa64383ffd81344defe69d97c661dbde51a70dadc0b1f688561b"),
        ("Amazon RDS eu-north-1 Root CA RSA4096 G1", "2121-05-24T22:03:20Z", "a91830f1068b9fedf5a3e13805e0efafdc6dab2c4903eb032f52884fee2110a7"),
        ("Amazon RDS eu-north-1 Root CA ECC384 G1", "2121-05-24T22:06:38Z", "7e0f13147f65b845268f62c446f2785040a007f8e92fb0e42987e9b848068da8"),
        ("Amazon RDS eu-south-1 Root CA RSA2048 G1", "2061-05-19T19:27:18Z", "8ea634c367d3f18a471da9bb38f833cbec4a408e472b58ad7d69bd47390a6640"),
        ("Amazon RDS eu-south-1 Root CA RSA4096 G1", "2121-05-19T19:33:21Z", "5c6ef8941085cb1060a14ab7bc439a3c21d3a704631b702b1393c0ab6cabb47d"),
        ("Amazon RDS eu-south-1 Root CA ECC384 G1", "2121-05-19T19:38:11Z", "b655ee075c71c0cd89bc2c0339e960f6ba9238efbc9b5d1ea8d257cf4fa0a424"),
        ("Amazon RDS eu-south-2 Root CA RSA2048 G1", "2062-05-23T19:16:32Z", "073d43d98b8ca4444b7321ff9887525c7804a76930770b2a202aca582caa234d"),
        ("Amazon RDS eu-south-2 Root CA RSA4096 G1", "2122-05-23T19:34:22Z", "cf6fbdc3c0bb45d94c092458d7c867f705423a4a5f16b398b72e3c339b15d5d3"),
        ("Amazon RDS eu-south-2 Root CA ECC384 G1", "2122-05-23T19:41:27Z", "a74816bc5f13d5653e81c172627428f66f485a34db1e19d0f4925c1c61cd504b"),
        ("Amazon RDS eu-west-1 Root CA RSA2048 G1", "2061-05-20T17:49:12Z", "6f7e01b62af24058417130b21e5fb9ad9f29b29c775c5107b657419010975886"),
        ("Amazon RDS eu-west-1 Root CA RSA4096 G1", "2121-05-20T17:53:54Z", "62e29ef90310947eed5d5546021d636008fad329fab9ea31ba1ae768b734f29a"),
        ("Amazon RDS eu-west-1 Root CA ECC384 G1", "2121-05-20T17:58:07Z", "88ecf027448f7198f3c1a6762474c4658dab35a18686af6b65de3c4023c6d0b2"),
        ("Amazon RDS eu-west-2 Root CA RSA2048 G1", "2061-05-21T23:46:24Z", "3455640af7798b30da9c6179b5e21e23d95dabb7873a12fec70b02092745f04e"),
        ("Amazon RDS eu-west-2 Root CA RSA4096 G1", "2121-05-21T23:51:22Z", "147ad44255877d39e1a5d247c3dba006cf4479cd031eea34ae071287553a0215"),
        ("Amazon RDS eu-west-2 Root CA ECC384 G1", "2121-05-21T23:55:21Z", "c990ee37225e4ecc989d9e5f81089614d1f6977db650d1d1ea61462812e71b02"),
        ("Amazon RDS eu-west-3 Root CA RSA2048 G1", "2061-05-25T23:18:33Z", "1a954c0f6ea17874d55d02c7f1948236bd32c926be5fd28ec5aedffbc036226b"),
        ("Amazon RDS eu-west-3 Root CA RSA4096 G1", "2121-05-25T23:22:33Z", "eab48bcff49f906eae57552efce499a4cfa42f9003a4e9549b182062891155cf"),
        ("Amazon RDS eu-west-3 Root CA ECC384 G1", "2121-05-25T23:26:12Z", "1a8027a4be83ff1e3cde85baa9d09c8b6cac0145ee5cc437389da4d3456d7fd9"),
        ("Amazon RDS il-central-1 Root CA RSA2048 G1", "2062-12-02T21:14:08Z", "a2b73ca650d3e47ba8360a912ff007612f80edc5aff31ddcecf4c0d29071ba16"),
        ("Amazon RDS il-central-1 Root CA RSA4096 G1", "2122-12-02T21:26:08Z", "6b8d99b4e5d5cbabd5d9bf02c263b46ca120ddd118655421d3d418b5f5aff9f9"),
        ("Amazon RDS il-central-1 Root CA ECC384 G1", "2122-12-02T21:32:20Z", "8c8475dccad184f53e92d55dc99293a2aad827cc9c96fb89d667836ae2a3130f"),
        ("Amazon RDS me-central-1 Root CA RSA2048 G1", "2062-05-07T00:20:09Z", "2b2a720f801b251f8cd4080c1cb56520020f0bafa56f90fb206e1b66dfc3d5a2"),
        ("Amazon RDS me-central-1 Root CA RSA4096 G1", "2122-05-07T01:40:23Z", "6420fc61de5715c965c04e1071c40ab8d6b42e19842b9228b683eb7f190a4552"),
        ("Amazon RDS me-central-1 Root CA ECC384 G1", "2122-05-07T01:44:37Z", "8056ffc06567b146a5f4649c7d77b20f82d63585bb097467ee281231c2e1bb4b"),
        ("Amazon RDS me-south-1 Root CA RSA2048 G1", "2061-05-20T18:09:16Z", "a42a4e21d76ef9f4b34801a13994f49afa9745573b71fc65dae504732ee3a863"),
        ("Amazon RDS me-south-1 Root CA RSA4096 G1", "2121-05-20T18:15:33Z", "6b9dd4a4d86d5b3cd5179355cd1ca157e71ba8470e6fc330245fa1f67febf8e5"),
        ("Amazon RDS me-south-1 Root CA ECC384 G1", "2121-05-20T18:19:55Z", "4c9be86992c1231cf519bb58b7277e8d86d88c76eea310bef7a5ec1c6eb9bd6b"),
        ("Amazon RDS me-west-1 Root CA RSA2048 G1", "2066-08-05T23:52:04Z", "e173326f59e1e4a05b672dfde29eeb6b60b01f63c225dd9855f52239f6f9a95f"),
        ("Amazon RDS me-west-1 Root CA RSA4096 G1", "2126-08-05T23:52:08Z", "e610bd75eb68cb5685240ceaf3a3801f070efa7d204e814d92a88dd3a150f37e"),
        ("Amazon RDS me-west-1 Root CA ECC384 G1", "2126-08-05T23:52:13Z", "a82f06311f121aaa236cc24bb5c3ee5fdafb8befc07a01c05335c2a0f69dacad"),
        ("Amazon RDS mx-central-1 Root CA RSA2048 G1", "2064-09-30T17:13:50Z", "0d43c47961cbd07bc2a37029393847073fb349ba00e6b65311eef33097270002"),
        ("Amazon RDS mx-central-1 Root CA RSA4096 G1", "2124-09-30T17:13:55Z", "3ddbeda037eacc4cf3e23027577c282af78a6ff60e69bc1ab608202280984bba"),
        ("Amazon RDS mx-central-1 Root CA ECC384 G1", "2124-09-30T17:13:59Z", "f8f9c9e6d38d970b9c8cbf464d6f2c71049ad5501ea3a1404af1a01dd7038094"),
        ("Amazon RDS sa-east-1 Root CA RSA2048 G1", "2061-05-19T19:06:26Z", "376e82dd0d72b3f4234e1dad34f7bc086d51947f8b343a887e3ae122e0fd212b"),
        ("Amazon RDS sa-east-1 Root CA RSA4096 G1", "2121-05-19T19:11:20Z", "4d895d0786fd52b513554e73a07c2c0df47138e834a4338866e4d4bdc85778a3"),
        ("Amazon RDS sa-east-1 Root CA ECC384 G1", "2121-05-19T19:16:01Z", "80ca8be42d38ea097fc733d79fc73d595f95f3834e04bb4efed15f1be53e8790"),
        ("Amazon RDS sa-west-1 Root CA RSA2048 G1", "2066-09-02T05:13:35Z", "483d559ddc101141056f5ebea2aaf7eeccecf9a894a9c5b3222ff638c933f150"),
        ("Amazon RDS sa-west-1 Root CA RSA4096 G1", "2126-09-02T05:13:39Z", "a071851cbe6a9f32336bb8e67aff90de68d377d3bc84cbbc9788d7cbe3696094"),
        ("Amazon RDS sa-west-1 Root CA ECC384 G1", "2126-09-02T05:13:44Z", "fceb483a994589a5c6928fcfa9affe3be01f1a2f911bbc6bd688605ab29f9d54"),
        ("Amazon RDS us-east-1 Root CA RSA2048 G1", "2061-05-25T23:34:57Z", "e4ce41d069f4bdcdb714259058961ee42ed18cf2bf627a3d647aff25437d4b68"),
        ("Amazon RDS us-east-1 Root CA RSA4096 G1", "2121-05-25T23:38:35Z", "1c753cf0334ff82a47e0d3205839c8549b7d9a8a3d9a685cccecc80f82fe97e6"),
        ("Amazon RDS us-east-1 Root CA ECC384 G1", "2121-05-25T23:41:55Z", "82d99e9e409703044c3f886f87a0408c96cd74dee2c9ba920e6553a32e372539"),
        ("Amazon RDS us-east-2 Root CA RSA2048 G1", "2061-05-22T00:04:44Z", "68996553f8c736aa4c56de4898e0947c208c81f0c9e2b57dea7bf718ef59512f"),
        ("Amazon RDS us-east-2 Root CA RSA4096 G1", "2121-05-22T00:11:06Z", "e48a40eb9ce3f24d9ede8947ccdb60b2970b1b2d75acc0e991e71ef8eac9dbfb"),
        ("Amazon RDS us-east-2 Root CA ECC384 G1", "2121-05-22T00:15:56Z", "6a026963875a74234cc4deaeed7f31c15ee31127e0755e6a889de9f23946f660"),
        ("Amazon RDS us-west-1 Root CA RSA2048 G1", "2061-05-19T20:04:06Z", "c044a867d2df87500e4f86f5188baf94d8b47497ea7033bad01907b6f2c82be3"),
        ("Amazon RDS us-west-1 Root CA RSA4096 G1", "2121-05-19T20:08:58Z", "f0bd8094918f0c8b767c2696b98bd2f44b9e3f67f948552234c955cb4a864e44"),
        ("Amazon RDS us-west-1 Root CA ECC384 G1", "2121-05-19T20:13:24Z", "9634bd929cb698e0327e4a315d6cab4c19b54fcbbf6a4e61f7edbec2139cb309"),
        ("Amazon RDS us-west-2 Root CA RSA2048 G1", "2061-05-24T22:59:00Z", "86e22f41c79b0de5777054189cfadbddf633a8a1dc09ef134db07a756e494abe"),
        ("Amazon RDS us-west-2 Root CA RSA4096 G1", "2121-05-24T23:03:20Z", "2888c2f870f2a58ebdeef3a3340b2f9810595b5a3466574f22ba97b778a5edbe"),
        ("Amazon RDS us-west-2 Root CA ECC384 G1", "2121-05-24T23:06:59Z", "01926d42a0dc63915005f3d2b8d7c07efd9451fc14889142d8c4fa6021a6a95e"),
    ]

    /// The DER bytes of a root’s PEM.
    static func der(_ root: CACertificate) -> [UInt8] {
        let blocks = CertificateList.pemBlocks(root.pem)
        return blocks.count == 1 ? Data(base64Encoded: blocks[0], options: .ignoreUnknownCharacters).map { [UInt8]($0) } ?? [] : []
    }

    /// A Name’s attributes, by object identifier, as the certificate writes them.
    static func attributes(_ name: DERElement) throws -> [String: String] {
        var values: [String: String] = [:]
        for relative in try name.children() {
            for attribute in try relative.children() {
                let parts = try attribute.children()
                values[try parts[0].objectIdentifier()] = String(decoding: parts[1].contents, as: UTF8.self)
            }
        }
        return values
    }

    /// A GeneralizedTime or UTCTime as a date.
    static func time(_ element: DERElement) -> Date? {
        let text = String(decoding: element.contents, as: UTF8.self)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = element.tag == 0x18 ? "yyyyMMddHHmmss'Z'" : "yyMMddHHmmss'Z'"
        return formatter.date(from: text)
    }

    @Test("The roots are the bundle’s 108 regional roots, three for each of 36 regions, each named once: catches a root dropped or a beta root trusted")
    func roots() {
        let names = AmazonRDSCertificates.roots.map(\.fileName)
        #expect(names.count == 108 && Set(names).count == 108)
        #expect(names == Self.expected.map(\.name))
        #expect(!names.contains { $0.contains("Beta") || $0.contains("Preview") })
        let regions = Set(names.compactMap { $0.split(separator: " ").dropFirst(2).first.map(String.init) })
        #expect(regions.count == 36)
        #expect(regions.isSuperset(of: AWSRegion.commercial.map(\.code)), "Every region that can be chosen has roots.")
        #expect(regions.subtracting(AWSRegion.commercial.map(\.code)) == ["me-west-1", "sa-west-1"], "The bundle’s two codes that AWS doesn’t list as regions are the only ones the menu leaves out.")
        for region in AWSRegion.commercial {
            for kind in ["RSA2048", "RSA4096", "ECC384"] {
                #expect(names.contains("Amazon RDS \(region.code) Root CA \(kind) G1"), "\(region.code) \(kind)")
            }
        }
    }

    @Test("Each root’s subject, expiry and SHA-256 fingerprint are the ones read from AWS’s bundle, and it’s self-signed: catches a damaged or swapped PEM")
    func subjectsExpiryAndFingerprints() throws {
        let iso = ISO8601DateFormatter()
        for (root, expected) in zip(AmazonRDSCertificates.roots, Self.expected) {
            let der = Self.der(root)
            #expect(!der.isEmpty, "\(expected.name)")
            #expect(IndependentSigV4.hex(SHA256.hash(data: der)) == expected.sha256, "\(expected.name)")
            let tbs = try DERReader.single(der).children()[0].children()
            let offset = tbs[0].tag == DERElement.contextSpecific(0) ? 1 : 0
            let issuer = tbs[offset + 2]
            let validity = try tbs[offset + 3].children()
            let subject = tbs[offset + 4]
            #expect(issuer == subject, "\(expected.name) isn’t self-signed")
            let attributes = try Self.attributes(subject)
            #expect(attributes == ["2.5.4.6": "US", "2.5.4.10": "Amazon Web Services, Inc.", "2.5.4.11": "Amazon RDS", "2.5.4.8": "WA",
                                   "2.5.4.3": expected.name, "2.5.4.7": "Seattle"], "\(expected.name)")
            #expect(Self.time(validity[1]) == iso.date(from: expected.notAfter), "\(expected.name)")
        }
    }

    @Test("Each root’s key is the kind and size its name says, and it’s a valid trust anchor today: catches an expired or unreadable root")
    func keysAndTrust() throws {
        for root in AmazonRDSCertificates.roots {
            let der = Self.der(root)
            let certificate = try #require(SecCertificateCreateWithData(nil, Data(der) as CFData), "\(root.fileName)")
            let key = try #require(SecCertificateCopyKey(certificate), "\(root.fileName)")
            let attributes = SecKeyCopyAttributes(key) as? [String: Any] ?? [:]
            let type = attributes[kSecAttrKeyType as String] as? String
            let bits = attributes[kSecAttrKeySizeInBits as String] as? Int
            switch root.fileName.split(separator: " ").dropLast().last {
            case "RSA2048": #expect(type == kSecAttrKeyTypeRSA as String && bits == 2048, "\(root.fileName)")
            case "RSA4096": #expect(type == kSecAttrKeyTypeRSA as String && bits == 4096, "\(root.fileName)")
            default: #expect(type == kSecAttrKeyTypeECSECPrimeRandom as String && bits == 384, "\(root.fileName)")
            }
            var trust: SecTrust?
            #expect(SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust) == errSecSuccess)
            let evaluated = try #require(trust)
            SecTrustSetAnchorCertificates(evaluated, [certificate] as CFArray)
            SecTrustSetAnchorCertificatesOnly(evaluated, true)
            var error: CFError?
            #expect(SecTrustEvaluateWithError(evaluated, &error), "\(root.fileName): \(String(describing: error))")
        }
    }

    @Test("The bundle and the certificate list hold every root, read once for TLS checks: catches a client trusting a partial list")
    func bundleAndList() {
        #expect(CertificateList.pemBlocks(AmazonRDSCertificates.bundle.pem).count == 108)
        #expect(AmazonRDSCertificates.certificateList?.certificates.count == 108)
        #expect(AmazonRDSCertificates.bundle.pem.hasPrefix("-----BEGIN CERTIFICATE-----") && AmazonRDSCertificates.bundle.pem.hasSuffix("-----END CERTIFICATE-----\n"))
        #expect(AmazonRDSCertificates.roots.allSatisfy { CertificateList.pemBlocks($0.pem).count == 1 })
    }
}

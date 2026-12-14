import Foundation

/// One pinned file of a model: where it goes in the model directory, its size and SHA256,
/// and where it comes from when that is not `name` in the model's own repo and revision.
struct ModelAsset: Sendable, Equatable {
    struct Source: Sendable, Equatable {
        let repo: String
        let revision: String
        let path: String
    }

    let name: String
    let size: Int64
    let sha256: String
    let source: Source?

    init(_ name: String, _ size: Int64, _ sha256: String, source: Source? = nil) {
        precondition(Self.isValidName(name), "Invalid model asset path: \(name)")
        self.name = name
        self.size = size
        self.sha256 = sha256
        self.source = source
    }

    /// A relative path that stays inside the model directory and is none of the names the
    /// store keeps for itself (its markers) or ignores (Finder's file).
    static func isValidName(_ name: String) -> Bool {
        name.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
            !["", ".", "..", ModelStore.ownerFile, ModelStore.stageFile, ModelStore.finderFile].contains(String(part))
        }
    }
}

struct ModelSpec: Sendable {
    let id: String
    let name: String
    let repo: String
    let revision: String
    let assets: [ModelAsset]
    // Every model runs in localvoice-engine and is only available with a configured
    // engine on this macOS or later.
    let minimumMacOS: Int

    var size: Int64 { assets.reduce(0) { $0 + $1.size } }

    func url(for asset: ModelAsset) -> URL {
        let source = asset.source ?? ModelAsset.Source(repo: repo, revision: revision, path: asset.name)
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#;")
        let path = source.path.addingPercentEncoding(withAllowedCharacters: allowed) ?? source.path
        return URL(string: "https://huggingface.co/\(source.repo)/resolve/\(source.revision)/\(path)")!
    }
}

private func compiled(_ bundle: String, _ files: [(String, Int64, String)]) -> [ModelAsset] {
    files.map { ModelAsset("\(bundle).mlmodelc/\($0.0)", $0.1, $0.2) }
}

// Files shared by both pinned Parakeet revisions. Small files are hashed from raw
// Git blobs (or resolved bytes for LFS); large sizes and SHA256s come from the LFS
// entries in the pinned Hugging Face trees.
private let parakeetCommon = compiled("Preprocessor", [
    ("analytics/coremldata.bin", 243, "c9beeb989c8d66f8be11df59bc6df277ec76cee404f6865b46243835ef562f6d"),
    ("coremldata.bin", 486, "dbde3f2300842c1fd51ef3ff948a0bcffe65ffd2dca10707f2509f32c1d65b1d"),
    ("metadata.json", 2841, "2a98699e22d279dd37fa1d238aeb1c6db1df0d6fad687775324157689d8f3acf"),
    ("model.mil", 28181, "4b8518a956450fec57f06c2a21bdffc26973f7f1fa6842fb38fe917f896b6b93"),
    ("weights/weight.bin", 491072, "129b76e3aeafa8afa3ea76d995b964b145fe83700d579f6ff42c4c38fa0968ea"),
]) + [
    ModelAsset("parakeet_vocab.json", 151122, "7ec60e05f1b24480736ec0eed40900f4626bce1fa9a60fd700ec7e2a59198735"),
]

// whisper.cpp's ggml conversions of Whisper Large V3 Turbo (OpenAI's v20240930 release)
// in ggerganov/whisper.cpp; sizes and SHA256s are the LFS entries of the pinned tree.
// One file each, kept under its Hugging Face name.
private let whisperCppRepo = "ggerganov/whisper.cpp"
private let whisperCppRevision = "5359861c739e955e79d9a303bcbc70fb988958b1"
enum ModelCatalog {
    // The Qwen revision, sizes, and LFS hashes are from the Hugging Face model API.
    // The small-file SHA256s were computed from the pinned raw files.
    private static let standard: [ModelSpec] = [
        // localvoice-engine (whisper.cpp v1.9.6, on Metal) loads the directory's one
        // ggml-*.bin file and needs nothing else: the tokenizer and mel filters are inside.
        // 8-bit decodes faster than F16 with the same text on the benchmark set and half
        // the memory; 5-bit is the small download.
        ModelSpec(
            id: "whisper-turbo", name: "Whisper Large V3 Turbo",
            repo: whisperCppRepo, revision: whisperCppRevision,
            assets: [ModelAsset("ggml-large-v3-turbo-q8_0.bin", 874188075,
                                "317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1")],
            minimumMacOS: 15
        ),
        ModelSpec(
            id: "whisper-turbo-q5", name: "Whisper Large V3 Turbo (Q5)",
            repo: whisperCppRepo, revision: whisperCppRevision,
            assets: [ModelAsset("ggml-large-v3-turbo-q5_0.bin", 574041195,
                                "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2")],
            minimumMacOS: 15
        ),
        // FluidAudio v0.18.4 AsrModels.loadLocal with the .int8 encoder. Ultra and Redux are
        // retrainings of Parakeet TDT 0.6B v3 with its component layout. No alternative
        // encoders, CTC head or .mlpackages.
        ModelSpec(
            id: "parakeet-ultra", name: "Parakeet Ultra",
            repo: "FluidInference/parakeet-ultra-coreml",
            revision: "95eaa59a39d4394f047a4dc5cce480388a60d1b6",
            assets: compiled("Encoder", [
                ("analytics/coremldata.bin", 243, "d87101d824d6723cf95304da33755c3c60e762663b9ef2b0c4bd0aa166a09a0d"),
                ("coremldata.bin", 514, "397a84a4062f563cbc5f56077c674f09a61d85be5090f61d2f1932afb92ac0fe"),
                ("model.mil", 1002653, "f5d601568a4171d99a314c0fe3f6bc67715da2623732a3fb566e050ea83e5848"),
                ("weights/weight.bin", 594211328, "315ba01f33cadbf601d43ac7f5c86208b7aa75fdaa34705c9869d5abe3521c9b"),
            ]) + compiled("Decoder", [
                ("analytics/coremldata.bin", 243, "fe92b6cfaa012abd5248c0bc877832f19807015abffc60d87b8ccc8ccb48b3b5"),
                ("coremldata.bin", 560, "3b06e66768f0df7e21795f50e2b29300e33eeb1a2579dc42c695279c2d308497"),
                ("model.mil", 13110, "956f600207f88396017ca5c96cfa3acd5bfee60835a5b44b762e033a8fb28955"),
                ("weights/weight.bin", 23604992, "02a0d219f281b9665bc10c8768649403b2eebbbf4b44c627041d948e0de11bb4"),
            ]) + compiled("JointDecisionv3", [
                ("analytics/coremldata.bin", 243, "68d38ca646aebafa7a9329e2efda50f5767c49e89fdb5f77f212072bb66f97c4"),
                ("coremldata.bin", 592, "5e3af5a4ce686f6c237cadbd9284e10d333bc0e1546633cd0e430e6194044bc4"),
                ("model.mil", 11777, "791b3c3cf3eb2079c84623fc880f6bba008d1366e5f8b03e9a8ed8bd4d7194a0"),
                ("weights/weight.bin", 12642764, "3f310b85b82341c53ec383025ab094a4e462ee1c592e1ad7c6bfe39cff66ca25"),
            ]) + parakeetCommon,
            minimumMacOS: 14
        ),
        ModelSpec(
            id: "parakeet-redux", name: "Parakeet Redux",
            repo: "FluidInference/parakeet-redux-coreml",
            revision: "8c5ef97a29cd120dc76b354b3f22b7fec3b486f9",
            assets: compiled("Encoder", [
                ("analytics/coremldata.bin", 243, "7862e972e09315df099d4bfd320743bf106acbf7fe4343317f9de45b0635d7b7"),
                ("coremldata.bin", 506, "ca0b212fe3c06c3ccd35e508fa61e4dfaad19dd0c55b82e4f5bf8711e7758fd9"),
                ("model.mil", 965906, "165487e314ed93c4a44dfec99d57be4e436e7c3dba6eef49fd3f0daf9de6d0d4"),
                ("weights/weight.bin", 182389312, "adbb5550dc6488717d3a1407b53122fbdb1af5e99c330ee20f8d8cfd9ec49252"),
            ]) + compiled("Decoder", [
                ("analytics/coremldata.bin", 243, "7f24e7248d57024c6f1c5a2ea306f4a6a89db45a363218523bb6410c4b1aecf0"),
                ("coremldata.bin", 560, "422da51d983e93a3e48cd6d46a17d6c32844452414c8e242fb0caaca2b8af5ed"),
                ("model.mil", 13110, "956f600207f88396017ca5c96cfa3acd5bfee60835a5b44b762e033a8fb28955"),
                ("weights/weight.bin", 23604992, "6c6c88c23ee5492a6b229e8cc636ddadb2b01ae0dd559d9cb63123bebf507d77"),
            ]) + compiled("JointDecisionv3", [
                ("analytics/coremldata.bin", 243, "fc857a756b8c9c9f31aa9e1062766cc0a82ac035ef369d6e1cbe97184921479c"),
                ("coremldata.bin", 592, "611ea653e2adede7cc1cfe70da36296844f97e95e2c7dd961d45230e5599389d"),
                ("model.mil", 11777, "791b3c3cf3eb2079c84623fc880f6bba008d1366e5f8b03e9a8ed8bd4d7194a0"),
                ("weights/weight.bin", 12642764, "73b0288acd115fc4c36038f66b6cbf49233182488febf5d8c787bea4009535f7"),
            ]) + parakeetCommon,
            minimumMacOS: 15
        ),
        // FluidAudio v0.18.4's UnifiedAsrManager computes log-mel in Swift and decodes
        // offline with the int8 encoder (15 s windows, merged on overlap).
        ModelSpec(
            id: "nemotron-unified-0.6b", name: "Nemotron Unified 0.6B",
            repo: "FluidInference/nemotron-labs-unified-asr-0.6b-coreml",
            revision: "bd13ddde81d3134719c520845346b3252daf3175",
            assets: compiled("coreml/nemotron_unified_encoder_int8", [
                ("analytics/coremldata.bin", 243, "e75b4052ae9ce0583e50ac3a950325786027efba123fc8ef4c63e9ded7998fbf"),
                ("coremldata.bin", 538, "f8cf423d71c81409ac8596932ce1c70a29908481c30baf50637ecd829e0ccb0c"),
                ("metadata.json", 3359, "853a0814adf4c2e96d2a8e00685b8ef7859ae98f596cc95bf88ce358fed2500f"),
                ("model.mil", 1089283, "9f54db0ae47592569f61b4792e431ef1743d10e0a19788e4a88d59e4804172e0"),
                ("weights/weight.bin", 599537984, "1b26ffb24eec5f5c72e29bb1eb2474151a3f47d33e4a4784937f1288bca29525"),
            ]) + compiled("coreml/nemotron_unified_decoder", [
                ("analytics/coremldata.bin", 243, "93b62b4a28bf99a52f496dff2b25022d907ded1918936490ed83f0493edbd01b"),
                ("coremldata.bin", 564, "9f5ae02afe1022a82c0cddbf3a48ceca947e9e34c33b28b3ce216dbe0b8297ad"),
                ("metadata.json", 3445, "70664a31626b36eda11becaa4b3b378efb7d368405b3eedb075cc4b5fa46f11e"),
                ("model.mil", 13106, "9c89bbd4cc33f55e3a04526e8f17e1dd6952fe2720c65bd61692dd4dec8a0349"),
                ("weights/weight.bin", 18360832, "ba1e400896aa4ba2e6fa989322401c38948a0c82cbc94d54bc7d2324d4a1acab"),
            ]) + compiled("coreml/nemotron_unified_joint_decision_single_step", [
                ("analytics/coremldata.bin", 243, "07dc3bb72c56aa7aa0e43173a4f89bf8474f28b110395a4123b266ace6526794"),
                ("coremldata.bin", 560, "8148c3f4980957565f5bbe05cff27f20c38f9e79b23c3bac19c0c218901c92ec"),
                ("metadata.json", 3262, "7cfe900ed38b8e564809b0972801741af1e93a267d491cf8a6b0e246b28c38c2"),
                ("model.mil", 9613, "6885efe2bffe960ac1220d89d6dca61e4eb5c09e454fcc8250d8cace3ab13fa5"),
                ("weights/weight.bin", 7384000, "2b69d8d77dbd0b57f949a2ca705ff49c179a65c241241a98bb16fa5a4e6e6acc"),
            ]) + [
                ModelAsset("coreml/metadata.json", 4139,
                           "e9cf68aa3283f3f5e9a94d4e587ee85eef1c921d8fba5d0587fbdf5e2f5ea08e"),
                ModelAsset("coreml/vocab.json", 67489,
                           "09ae4e49089dd601216ec052dd8bbd474a3709db6e332478ce6a54e47da2ad22"),
            ],
            minimumMacOS: 14
        ),
        // localvoice-engine (speech-swift 0.0.30) loads every *.safetensors in the
        // directory and the Qwen2 BPE files; a single weights file needs no index. It
        // ignores the rest of the repo (chat template, preprocessor and generation
        // config). The weights are byte-identical to aufklarer/Qwen3-ASR-1.7B-MLX-8bit,
        // which speech-swift is built for.
        ModelSpec(
            id: "qwen3-asr-1.7b", name: "Qwen3-ASR 1.7B (8-bit)",
            repo: "mlx-community/Qwen3-ASR-1.7B-8bit",
            revision: "a8379a2e2f9e313c9292cdf1af4055ab56d50d55",
            assets: [
                ModelAsset("config.json", 7188,
                           "1b76b3b6c655fc54595da025f7a96474ad9fa86363303fbdd61a7d8483ccfaf7"),
                ModelAsset("model.safetensors", 2463307541,
                           "bf304b009cc7eca79283056f787b44c952d24ac22cec787b39732bba3c23c13c"),
                ModelAsset("vocab.json", 2776833,
                           "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
                ModelAsset("merges.txt", 1671853,
                           "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
                ModelAsset("tokenizer_config.json", 12487,
                           "4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c"),
            ],
            minimumMacOS: 15
        ),
    ]

    static let all: [ModelSpec] = standard.flatMap { model -> [ModelSpec] in
        guard model.id == "nemotron-unified-0.6b" else { return [model] }
        let shared = model.assets.filter { !$0.name.hasPrefix("coreml/nemotron_unified_encoder_") }
        let encoder = compiled("coreml/nemotron_unified_encoder_streaming_70_2_5_int8", [
            ("analytics/coremldata.bin", 243, "ecc06eb0199c59802b50d02868a41392a629f5f6b4004a238ce4d4fd9e81f29f"),
            ("coremldata.bin", 559, "5767297bf220f4c57039421631b6dffb9749fbebcfc4990de04a5a6233a730e3"),
            ("metadata.json", 3394, "09a2349f81e8c22829a034df25350c4d969771ed4faf2198836e5d72affc3e96"),
            ("model.mil", 906091, "cb2893ce47c09f7742d28dbe4d5199d97a572c8698b5d5d0864e9047e002b38a"),
            ("weights/weight.bin", 594120320, "6956eda121ca947bbe094df7eb8ca79fcc14a673aa3412b3ac437377291a9ae9"),
        ])
        return [model, ModelSpec(
            id: "nemotron-unified-streaming", name: "Nemotron Unified 0.6B",
            repo: model.repo, revision: model.revision, assets: encoder + shared, minimumMacOS: model.minimumMacOS
        )]
    }
}

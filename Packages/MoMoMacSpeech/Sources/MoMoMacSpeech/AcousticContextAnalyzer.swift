import Foundation

/// Aggregated acoustic event tag computed across multiple windows of an audio chunk (Lesson #4:
/// multi-window ratio & consecutive-window continuity instead of noisy single-frame peaks).
public struct AcousticTagMetric: Codable, Equatable, Sendable {
    public let label: String
    public let rawLabel: String
    public let category: String
    public let windowRatio: Double
    public let consecutiveWindows: Int
    public let hitWindows: Int
    public let totalWindows: Int
    public let meanConfidence: Double
    public let peakConfidence: Double

    public init(
        label: String,
        rawLabel: String,
        category: String,
        windowRatio: Double,
        consecutiveWindows: Int,
        hitWindows: Int,
        totalWindows: Int,
        meanConfidence: Double,
        peakConfidence: Double
    ) {
        self.label = label
        self.rawLabel = rawLabel
        self.category = category
        self.windowRatio = windowRatio
        self.consecutiveWindows = consecutiveWindows
        self.hitWindows = hitWindows
        self.totalWindows = totalWindows
        self.meanConfidence = meanConfidence
        self.peakConfidence = peakConfidence
    }
}

/// Structured acoustic context emitted for every 60s chunk (both speech and non-speech) and
/// propagated to transcription windows, Situational Context, Dream, and Life Illustrations.
public struct AcousticAnalysisResult: Codable, Equatable, Sendable {
    public let engine: String
    public let durationSec: Double
    public let totalWindows: Int
    public let elapsedMs: Double
    public let speechRatio: Double
    public let musicRatio: Double
    public let bgmDominant: Bool
    public let mediaLikely: Bool
    public let tags: [AcousticTagMetric]
    public let sceneHints: [String]

    public init(
        engine: String,
        durationSec: Double,
        totalWindows: Int,
        elapsedMs: Double,
        speechRatio: Double,
        musicRatio: Double,
        bgmDominant: Bool,
        mediaLikely: Bool,
        tags: [AcousticTagMetric],
        sceneHints: [String]
    ) {
        self.engine = engine
        self.durationSec = durationSec
        self.totalWindows = totalWindows
        self.elapsedMs = elapsedMs
        self.speechRatio = speechRatio
        self.musicRatio = musicRatio
        self.bgmDominant = bgmDominant
        self.mediaLikely = mediaLikely
        self.tags = tags
        self.sceneHints = sceneHints
    }

    public static func empty(durationSec: Double, engine: String = "none") -> AcousticAnalysisResult {
        AcousticAnalysisResult(
            engine: engine,
            durationSec: durationSec,
            totalWindows: 0,
            elapsedMs: 0,
            speechRatio: 0,
            musicRatio: 0,
            bgmDominant: false,
            mediaLikely: false,
            tags: [],
            sceneHints: []
        )
    }
}

public enum AcousticEnginePreference: String, Codable, Sendable {
    /// Prefer MIT AST AudioSet CoreML (527 classes) when installed, fail-open to Apple SoundAnalysis.
    case auto
    /// Force MIT AST AudioSet CoreML only (returns empty if unavailable).
    case ast
    /// Force Apple SoundAnalysis (`SNClassifySoundRequest(.version1)`) only.
    case soundAnalysis = "sound_analysis"
}

/// Unified fail-open acoustic scene & sound-event analyzer for MoMo Agent.
///
/// Design invariants:
/// - **Fail-open**: acoustic analysis never blocks or discards speech transcription.
/// - **Multi-window ratio over single-frame peaks**: requires multi-window coverage / consecutive
///   window hits on full chunks to prevent transient false positives.
/// - **Dual-engine normalization**: normalizes both 527-class MIT AudioSet AST and 303-class Apple
///   `SoundAnalysis` labels into one canonical Life Context taxonomy + concise Chinese scene hints.
public enum AcousticContextAnalyzer {
    public struct CanonicalDescriptor: Sendable {
        public let canonical: String
        public let category: String
        public let sceneHint: String?
        /// Higher priority wins when collapsing fine-grained subclasses into a concise hint list.
        public let priority: Int
        /// Salient short events (pets, doorbells, laughter) may pass on high confidence even if brief.
        public let allowBriefHighConfidence: Bool
    }

    /// Runs acoustic scene/event tagging directly on in-memory 16 kHz Float32 PCM (zero disk I/O).
    public static func analyze(
        samples: [Float],
        bundleManager: CoreMLBundleManager?,
        preference: AcousticEnginePreference = .auto
    ) -> AcousticAnalysisResult {
        let durationSec = Double(samples.count) / Double(AudioSetMelFrontend.sampleRate)
        guard !samples.isEmpty else {
            return .empty(durationSec: 0)
        }

        if preference == .auto || preference == .ast {
            if let manager = bundleManager, manager.audioSetAvailable,
               let ast = try? manager.getAudioSetAST(),
               let (windows, elapsedMs) = try? ast.analyze(samples: samples),
               !windows.isEmpty {
                return aggregate(
                    windows: windows,
                    durationSec: durationSec,
                    elapsedMs: elapsedMs,
                    engine: "ast_audioset_coreml",
                    hitThreshold: 0.16
                )
            }
            if preference == .ast {
                return .empty(durationSec: durationSec, engine: "ast_unavailable")
            }
        }

        if preference == .auto || preference == .soundAnalysis {
            if let (windows, elapsedMs) = AppleSoundAnalyzer.shared.analyze(samples: samples),
               !windows.isEmpty {
                return aggregate(
                    windows: windows,
                    durationSec: durationSec,
                    elapsedMs: elapsedMs,
                    engine: "apple_sound_analysis",
                    hitThreshold: 0.22
                )
            }
        }

        return .empty(durationSec: durationSec, engine: "none")
    }

    /// Aggregates per-window predictions into multi-window ratios, consecutive streaks, BGM dominance,
    /// and Life Context scene hints. Exposed internally/publicly for deterministic unit testing.
    public static func aggregate(
        windows: [AcousticWindowObservation],
        durationSec: Double,
        elapsedMs: Double,
        engine: String,
        hitThreshold: Double = 0.18
    ) -> AcousticAnalysisResult {
        let total = windows.count
        guard total > 0 else { return .empty(durationSec: durationSec, engine: engine) }

        struct Accumulator {
            let descriptor: CanonicalDescriptor
            var bestRawLabel: String
            var bestRawConf: Double
            var hitWindows: Int = 0
            var currentRun: Int = 0
            var maxRun: Int = 0
            var confSum: Double = 0
            var peakConf: Double = 0
        }

        var accum: [String: Accumulator] = [:]
        var speechWindows = 0
        var musicWindows = 0
        var mediaWindows = 0

        for win in windows {
            // Collapse multiple raw subclasses hitting the same canonical tag within a single window.
            var perWindowBest: [String: (raw: String, conf: Double, desc: CanonicalDescriptor)] = [:]
            var winHasSpeech = false
            var winHasMusic = false
            var winHasMedia = false

            for (rawLabel, conf) in win.scores where conf >= hitThreshold {
                guard let desc = canonicalize(rawLabel) else { continue }
                if desc.canonical == "speech" {
                    winHasSpeech = true
                }
                if desc.canonical == "music" || desc.canonical == "singing" || desc.canonical == "musical_instrument" {
                    winHasMusic = true
                }
                if desc.category == "media_bgm" {
                    winHasMedia = true
                }
                if let existing = perWindowBest[desc.canonical] {
                    if conf > existing.conf {
                        perWindowBest[desc.canonical] = (rawLabel, conf, desc)
                    }
                } else {
                    perWindowBest[desc.canonical] = (rawLabel, conf, desc)
                }
            }

            if winHasSpeech { speechWindows += 1 }
            if winHasMusic { musicWindows += 1 }
            if winHasMedia { mediaWindows += 1 }

            // Update streaks for all seen canonical tags
            let activeKeys = Set(perWindowBest.keys)
            for key in Array(accum.keys) where !activeKeys.contains(key) {
                accum[key]?.currentRun = 0
            }
            for (key, hit) in perWindowBest {
                if var entry = accum[key] {
                    entry.hitWindows += 1
                    entry.currentRun += 1
                    entry.maxRun = max(entry.maxRun, entry.currentRun)
                    entry.confSum += hit.conf
                    if hit.conf > entry.peakConf {
                        entry.peakConf = hit.conf
                    }
                    if hit.conf > entry.bestRawConf {
                        entry.bestRawConf = hit.conf
                        entry.bestRawLabel = hit.raw
                    }
                    accum[key] = entry
                } else {
                    accum[key] = Accumulator(
                        descriptor: hit.desc,
                        bestRawLabel: hit.raw,
                        bestRawConf: hit.conf,
                        hitWindows: 1,
                        currentRun: 1,
                        maxRun: 1,
                        confSum: hit.conf,
                        peakConf: hit.conf
                    )
                }
            }
        }

        let speechRatio = round3(Double(speechWindows) / Double(total))
        let musicRatio = round3(Double(musicWindows) / Double(total))
        let mediaRatio = round3(Double(mediaWindows) / Double(total))

        // Lesson #4: Multi-frame gating — require strong multi-window dominance for BGM/media flag.
        let bgmDominant = musicRatio >= 0.60 && musicRatio > speechRatio * 1.5
        let mediaLikely = bgmDominant || (mediaRatio >= 0.65 && speechRatio <= 0.35)

        // Filter out transient single-frame glitches on multi-window chunks.
        let requireSustained = total >= 3
        var metrics: [AcousticTagMetric] = []
        for (_, entry) in accum {
            let ratio = Double(entry.hitWindows) / Double(total)
            let meanConf = entry.confSum / Double(max(1, entry.hitWindows))
            if requireSustained {
                let sustained = entry.maxRun >= 2 || ratio >= 0.25
                let briefSalient = entry.descriptor.allowBriefHighConfidence && entry.peakConf >= 0.55
                guard sustained || briefSalient else { continue }
            } else {
                guard entry.peakConf >= max(hitThreshold, 0.22) else { continue }
            }
            metrics.append(AcousticTagMetric(
                label: entry.descriptor.canonical,
                rawLabel: entry.bestRawLabel,
                category: entry.descriptor.category,
                windowRatio: round3(ratio),
                consecutiveWindows: entry.maxRun,
                hitWindows: entry.hitWindows,
                totalWindows: total,
                meanConfidence: round3(meanConf),
                peakConfidence: round3(entry.peakConf)
            ))
        }

        // Rank non-speech life context & sustained tags ahead of generic speech noise.
        metrics.sort { lhs, rhs in
            let lNonSpeech = lhs.label != "speech"
            let rNonSpeech = rhs.label != "speech"
            if lNonSpeech != rNonSpeech { return lNonSpeech }
            if abs(lhs.windowRatio - rhs.windowRatio) > 0.05 {
                return lhs.windowRatio > rhs.windowRatio
            }
            if lhs.consecutiveWindows != rhs.consecutiveWindows {
                return lhs.consecutiveWindows > rhs.consecutiveWindows
            }
            return lhs.meanConfidence > rhs.meanConfidence
        }
        if metrics.count > 8 {
            metrics = Array(metrics.prefix(8))
        }

        // Build concise, deduplicated Chinese Life Context hints.
        var hints: [String] = []
        var seenHints = Set<String>()
        if bgmDominant {
            hints.append("背景音乐/外放占比高")
            seenHints.insert("背景音乐/外放占比高")
        }
        for tag in metrics {
            guard tag.label != "speech" else { continue }
            if bgmDominant && (tag.label == "music" || tag.label == "singing" || tag.label == "musical_instrument") {
                continue
            }
            if let desc = canonicalize(tag.label), let hint = desc.sceneHint, seenHints.insert(hint).inserted {
                hints.append(hint)
            }
            if hints.count >= 4 { break }
        }

        return AcousticAnalysisResult(
            engine: engine,
            durationSec: round3(durationSec),
            totalWindows: total,
            elapsedMs: round2(elapsedMs),
            speechRatio: speechRatio,
            musicRatio: musicRatio,
            bgmDominant: bgmDominant,
            mediaLikely: mediaLikely,
            tags: metrics,
            sceneHints: hints
        )
    }

    /// Maps raw AudioSet (527-class) AND Apple SoundAnalysis (303-class) labels into MoMo Agent's
    /// unified Life Context acoustic taxonomy. Returns `nil` for uninformative noise labels like
    /// "Silence" or "Inside, small room" that don't help downstream reasoning.
    public static func canonicalize(_ rawLabel: String) -> CanonicalDescriptor? {
        let key = rawLabel
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: " ")
        guard !key.isEmpty else { return nil }

        // Drop generic room acoustics / silence labels that add zero life context.
        if key == "silence" || key.hasPrefix("inside,") || key.hasPrefix("inside ") || key.hasPrefix("outside,") || key.hasPrefix("outside ") || key == "white noise" || key == "pink noise" || key == "noise" || key == "hum" || key == "buzz" || key == "static" {
            return nil
        }

        // Speech & conversation
        if key == "speech" || key.contains("conversation") || key.contains("narration") || key.contains("monologue") || key.contains("male speech") || key.contains("female speech") || key.contains("child speech") || key.contains("whisper") {
            return CanonicalDescriptor(canonical: "speech", category: "speech", sceneHint: nil, priority: 1, allowBriefHighConfidence: false)
        }

        // Pets (Cats & Dogs — high value for MoMo household life context!)
        if key == "cat meow" || key.contains("meow") || key.contains("caterwaul") || key == "cat" {
            return CanonicalDescriptor(canonical: "cat_meow", category: "pet", sceneHint: "猫咪叫声", priority: 10, allowBriefHighConfidence: true)
        }
        if key == "cat purr" || key.contains("purr") {
            return CanonicalDescriptor(canonical: "cat_purr", category: "pet", sceneHint: "猫咪呼噜声", priority: 10, allowBriefHighConfidence: true)
        }
        if key == "dog bark" || key == "dog" || key.contains("bark") || key.contains("bow-wow") || key.contains("yip") || key.contains("growling") {
            return CanonicalDescriptor(canonical: "dog_bark", category: "pet", sceneHint: "狗叫声", priority: 10, allowBriefHighConfidence: true)
        }

        // Work / Desk / Keyboard / Mouse
        if key == "typing computer keyboard" || key.contains("computer keyboard") || key.contains("typing") || key.contains("typewriter") || key == "keyboard typing" {
            return CanonicalDescriptor(canonical: "typing_computer_keyboard", category: "work_typing", sceneHint: "键盘敲击(办公)", priority: 9, allowBriefHighConfidence: false)
        }
        if key == "mouse click" || key.contains("clicking") {
            return CanonicalDescriptor(canonical: "clicking", category: "work_typing", sceneHint: "鼠标/按键声", priority: 5, allowBriefHighConfidence: false)
        }

        // Kitchen / Cooking / Eating / Coffee
        if key == "frying food" || key.contains("frying") || key.contains("sizzle") {
            return CanonicalDescriptor(canonical: "frying_food", category: "kitchen_cooking", sceneHint: "烹饪/炒菜", priority: 9, allowBriefHighConfidence: false)
        }
        if key == "chopping food" || key.contains("chopping") || key.contains("cutlery") || key.contains("dishes, pots") || key == "dishes pots pans" || key == "kitchen dishes" {
            return CanonicalDescriptor(canonical: "kitchen_dishes", category: "kitchen_cooking", sceneHint: "厨房/餐具声", priority: 8, allowBriefHighConfidence: false)
        }
        if key == "coffee pouring" || key.contains("pour") || key.contains("boiling") || key.contains("kettle") || key.contains("microwave") || key.contains("blender") || key == "kitchen appliance" {
            return CanonicalDescriptor(canonical: "kitchen_appliance", category: "kitchen_cooking", sceneHint: "倒水/冲泡/厨房家电", priority: 7, allowBriefHighConfidence: false)
        }
        if key.contains("chewing") || key.contains("biting") || key.contains("eating") || key.contains("sipping") || key == "eating drinking" {
            return CanonicalDescriptor(canonical: "eating_drinking", category: "kitchen_cooking", sceneHint: "用餐/喝水", priority: 7, allowBriefHighConfidence: false)
        }

        // Weather & Nature
        if key == "rain" || key.contains("raindrop") || key.contains("rain on surface") {
            return CanonicalDescriptor(canonical: "rain", category: "weather_nature", sceneHint: "雨声", priority: 9, allowBriefHighConfidence: false)
        }
        if key.contains("thunder") {
            return CanonicalDescriptor(canonical: "thunder", category: "weather_nature", sceneHint: "雷雨声", priority: 9, allowBriefHighConfidence: true)
        }
        if key == "wind" || key.contains("wind noise") || key.contains("rustling leaves") {
            return CanonicalDescriptor(canonical: "wind", category: "weather_nature", sceneHint: "户外风声", priority: 6, allowBriefHighConfidence: false)
        }
        if key == "bird" || key.contains("bird") || key.contains("chirp") || key.contains("tweet") || key.contains("crow") {
            return CanonicalDescriptor(canonical: "bird", category: "weather_nature", sceneHint: "户外鸟鸣", priority: 8, allowBriefHighConfidence: false)
        }
        if key == "water" || key == "water nature" || key.contains("stream") || key.contains("waterfall") || key.contains("ocean") || key.contains("waves") {
            return CanonicalDescriptor(canonical: "water_nature", category: "weather_nature", sceneHint: "流水/海浪声", priority: 7, allowBriefHighConfidence: false)
        }

        // Transit & Commute
        if key == "subway train" || key.contains("subway") || key.contains("metro") || key.contains("train") || key.contains("rail") {
            return CanonicalDescriptor(canonical: "subway_train", category: "transit_commute", sceneHint: "地铁/轨道交通", priority: 9, allowBriefHighConfidence: false)
        }
        if key == "traffic" || key.contains("traffic") || key.contains("roadway") || key.contains("car passing") || key.contains("motor vehicle") || key.contains("bus") || key.contains("motorcycle") || key.contains("honk") || key.contains("car horn") || key == "car" || key == "vehicle" {
            return CanonicalDescriptor(canonical: "traffic", category: "transit_commute", sceneHint: "街道/乘车交通声", priority: 8, allowBriefHighConfidence: false)
        }
        if key.contains("aircraft") || key.contains("airplane") || key.contains("jet engine") || key.contains("helicopter") {
            return CanonicalDescriptor(canonical: "aircraft", category: "transit_commute", sceneHint: "飞机/航空声", priority: 8, allowBriefHighConfidence: false)
        }
        if key.contains("footsteps") || key.contains("walk,") || key == "walking" {
            return CanonicalDescriptor(canonical: "footsteps", category: "transit_commute", sceneHint: "步行脚步声", priority: 7, allowBriefHighConfidence: false)
        }

        // Media / Music / BGM / TV
        if key == "music" || key.contains("background music") || key.contains("pop music") || key.contains("rock music") || key.contains("hip hop") || key.contains("classical music") || key.contains("electronic music") || key.contains("jazz") || key.contains("soundtrack") || key.contains("video game music") || key.contains("lullaby") || key.contains("jingle") {
            return CanonicalDescriptor(canonical: "music", category: "media_bgm", sceneHint: "背景音乐", priority: 8, allowBriefHighConfidence: false)
        }
        if key == "singing" || key.contains("singing") || key.contains("choir") || key.contains("humming") || key.contains("rapping") {
            return CanonicalDescriptor(canonical: "singing", category: "media_bgm", sceneHint: "歌声/演唱", priority: 7, allowBriefHighConfidence: false)
        }
        if key == "musical instrument" || key.contains("piano") || key.contains("guitar") || key.contains("drum") || key.contains("violin") || key.contains("instrument") || key.contains("synthesizer") {
            return CanonicalDescriptor(canonical: "musical_instrument", category: "media_bgm", sceneHint: "乐器/音乐", priority: 7, allowBriefHighConfidence: false)
        }
        if key == "tv media" || key.contains("television") || key.contains("radio") {
            return CanonicalDescriptor(canonical: "tv_media", category: "media_bgm", sceneHint: "电视/广播外放", priority: 9, allowBriefHighConfidence: false)
        }

        // Social Ambience & Emotions
        if key == "laughter" || key.contains("laughter") || key.contains("giggle") || key.contains("chuckle") || key.contains("snicker") {
            return CanonicalDescriptor(canonical: "laughter", category: "social_ambience", sceneHint: "笑声(轻松氛围)", priority: 9, allowBriefHighConfidence: true)
        }
        if key == "applause" || key.contains("applause") || key.contains("clapping") || key.contains("cheering") {
            return CanonicalDescriptor(canonical: "applause", category: "social_ambience", sceneHint: "掌声/欢呼", priority: 8, allowBriefHighConfidence: true)
        }
        if key == "chatter" || key.contains("chatter") || key.contains("crowd") || key.contains("hubbub") || key.contains("babble") {
            return CanonicalDescriptor(canonical: "chatter", category: "social_ambience", sceneHint: "多人交谈/公共场所", priority: 8, allowBriefHighConfidence: false)
        }

        // Body & Health cues
        if key == "snoring" || key.contains("snoring") {
            return CanonicalDescriptor(canonical: "snoring", category: "body_emotion", sceneHint: "鼾声(睡眠)", priority: 9, allowBriefHighConfidence: false)
        }
        if key == "cough" || key.contains("cough") || key.contains("throat clearing") {
            return CanonicalDescriptor(canonical: "cough", category: "body_emotion", sceneHint: "咳嗽声", priority: 8, allowBriefHighConfidence: true)
        }
        if key == "sneeze" || key.contains("sneeze") {
            return CanonicalDescriptor(canonical: "sneeze", category: "body_emotion", sceneHint: "打喷嚏", priority: 7, allowBriefHighConfidence: true)
        }
        if key == "sigh yawn" || key.contains("sigh") || key.contains("yawn") {
            return CanonicalDescriptor(canonical: "sigh_yawn", category: "body_emotion", sceneHint: "叹气/哈欠", priority: 6, allowBriefHighConfidence: true)
        }
        if key.contains("crying") || key.contains("sobbing") {
            return CanonicalDescriptor(canonical: "crying", category: "body_emotion", sceneHint: "哭声", priority: 9, allowBriefHighConfidence: true)
        }

        // Household / Home activities
        if key == "water household" || key.contains("shower") || key.contains("water tap") || key.contains("faucet") || key.contains("bathtub") || key.contains("sink") || key.contains("toilet flush") {
            return CanonicalDescriptor(canonical: "water_household", category: "household", sceneHint: "洗漱/水流声", priority: 7, allowBriefHighConfidence: false)
        }
        if key == "home appliance" || key.contains("hair dryer") || key.contains("vacuum") || key.contains("washing machine") || key.contains("electric toothbrush") || key.contains("shaver") {
            return CanonicalDescriptor(canonical: "home_appliance", category: "household", sceneHint: "居家电器(吹风机/清洁)", priority: 7, allowBriefHighConfidence: false)
        }
        if key == "door knock" || key.contains("doorbell") || key.contains("knock") || key == "door" {
            return CanonicalDescriptor(canonical: "door_knock", category: "household", sceneHint: "敲门/开关门", priority: 7, allowBriefHighConfidence: true)
        }
        if key == "alarm ring" || key.contains("alarm") || key.contains("siren") || key.contains("telephone") || key.contains("ringtone") {
            return CanonicalDescriptor(canonical: "alarm_ring", category: "household", sceneHint: "闹钟/铃声/警报", priority: 8, allowBriefHighConfidence: true)
        }
        if key == "sports" || key.contains("basketball") || key.contains("ping pong") || key.contains("tennis") || key.contains("gym") || key.contains("swimming") {
            return CanonicalDescriptor(canonical: "sports", category: "social_ambience", sceneHint: "运动场景", priority: 8, allowBriefHighConfidence: false)
        }

        return nil
    }

    private static func round3(_ x: Double) -> Double { (x * 1000.0).rounded() / 1000.0 }
    private static func round2(_ x: Double) -> Double { (x * 100.0).rounded() / 100.0 }
}

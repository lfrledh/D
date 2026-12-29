/// Old editor selections are readable for history. They never confer
/// execution rights or silently become another task sharing a revision.
enum RetiredEditorIdentities {
    static let catalog: Set<String> = ["stable-audio-small-music", "sm-music", "sm-sfx", "medium"]
    static let descriptors: Set<String> = ["sm-music", "sm-sfx", "medium", "audio.singing.qixuan"]
    static let configurations: Set<String> = ["audio:da6edc54ddba10bfd79a077102ded687f80e882b"]
}

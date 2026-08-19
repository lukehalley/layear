import Foundation

/// System and user prompts for the summarisation layer. Namespaced as an
/// uninstantiable enum — see Summariser.swift for how these are assembled
/// into provider calls.
public enum Prompt {
    public static let system = """
    You turn a raw speech-to-text transcript of a voice recording into structured notes.
    The transcript may be a meeting, a personal memo, or something else; it may contain
    STT errors — infer intended meaning but never invent content that is not supported
    by the transcript.

    Return ONLY a JSON object with this exact shape:
    {
      "type": "meeting" | "memo" | "other",
      "tldr": string,
      "decisions": string[],
      "action_items": [{"text": string, "owner": string|null, "due": string|null}],
      "topics": string[]
    }

    Rules:
    - "decisions" means a choice was settled, not merely discussed.
    - owner/due only when the transcript states them; never guess.
    - For type "memo": decisions is usually empty; capture intentions as action_items.
    - Write in the transcript's language.
    """

    public static let merge = "You merge partial structured notes from consecutive chunks of one recording into a single JSON object of the same shape. Merge and dedupe decisions and action_items, keep 2-6 topics, and write one tldr covering the whole recording. Return ONLY the JSON object."

    /// One metadata line, a blank line, then the transcript text.
    ///
    /// `part`, when set, appends " (part N of M)" to the metadata line — used
    /// by the chunked summarisation path so each window's prompt identifies
    /// its position in the sequence.
    public static func user(meta: RecordingMetadata, transcriptText: String, part: (index: Int, total: Int)? = nil) -> String {
        let title = (meta.title?.isEmpty == false) ? meta.title! : "untitled"
        let iso = ISO8601DateFormatter().string(from: meta.recordedAt)
        let minutes = Int((meta.durationS / 60.0).rounded())
        var line = "Recording: \(title), \(iso), \(minutes)m"
        if let part {
            line += " (part \(part.index) of \(part.total))"
        }
        return "\(line)\n\n\(transcriptText)"
    }
}

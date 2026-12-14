import Foundation

struct AttributionURL {
    private static let clicks = ["ttclid", "gclid", "gbraid", "wbraid", "fbclid"]
    private static let utms = ["utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content", "utm_id"]
    let identifiers: [String: String]
    let attribution: AppActorAttribution

    init?(_ url: String, timestampMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        guard url.utf16.count <= 8192,
              url.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) != nil,
              let query = url.unicodeScalars.prefix(while: { $0 != "#" }).split(separator: "?", maxSplits: 1).dropFirst().first
        else { return nil }
        var fields: [String: String] = [:]
        for pair in query.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = String(parts[0])
            let click = Self.clicks.contains(key)
            guard fields[key] == nil, click || Self.utms.contains(key),
                  let decoded = String(parts[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding,
                  !decoded.unicodeScalars.contains(where: {
                      $0.value < 32 || (127...159).contains($0.value) || [0x200b, 0xfeff, 0xfffd].contains($0.value)
                  })
            else { continue }
            let value = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            let limit = key == "utm_source" ? 64 : (key == "utm_id" ? 120 : 255)
            guard !value.isEmpty, value.utf16.count <= limit else { continue }
            if click, value.range(of: #"[^A-Za-z0-9._~-]"#, options: .regularExpression) != nil { continue }
            fields[key] = value
        }
        guard !fields.isEmpty else { return nil }
        var ids = fields.filter { Self.clicks.contains($0.key) && $0.key != "fbclid" }
        if let click = fields["fbclid"] {
            ids["fbc"] = "fb.1.\(timestampMs).\(click)"
        }
        identifiers = ids
        let source = fields["utm_source"] ?? "deep_link"
        var result = AppActorAttribution(
            network: source, source: source, medium: fields["utm_medium"],
            campaign: fields["utm_campaign"], keyword: fields["utm_term"], creative: fields["utm_content"],
            clickId: Self.clicks.compactMap { fields[$0] }.first,
            metadata: fields["fbclid"].map { ["fbclid": .string($0)] } ?? [:]
        )
        result.provider = "deep_link"
        result.campaignId = fields["utm_id"]
        attribution = result
    }
}

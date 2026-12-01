import Foundation

@main
struct HistoryRefreshTests {
    static func main() async throws {
        func rows(_ range: ClosedRange<Int>) throws -> [StoredMessage] {
            let data = try JSONSerialization.data(withJSONObject: range.map { ["id": $0, "role": "tool"] })
            return try JSONDecoder().decode([StoredMessage].self, from: data)
        }
        let loaded = try rows(1...150)
        for additions in [0, 49, 100, 163] {
            let all = try rows(1...(150 + additions))
            func page(_ offset: Int) -> MessagesPage {
                let end = all.count - offset
                let start = max(0, end - 100)
                return MessagesPage(data: Array(all[start..<end]), hasMore: start > 0, nextOffset: offset + 100)
            }
            let merged = try await HistoryPaging.refresh(stored: loaded, first: page(0), fetch: page)
            precondition(merged.rows == all && !merged.hasOlder)
            let window = Array(loaded[50...])
            let kept = try await HistoryPaging.refresh(stored: window, first: page(0), fetch: page)
            precondition(kept.rows == Array(all[50...]) && kept.hasOlder)
            precondition(page(kept.offset).data.contains { $0.id == 50 })
            let replay = try await HistoryPaging.refresh(stored: merged.rows, first: page(0), fetch: page)
            precondition(replay.rows == all && replay.offset == merged.offset)
        }
        print("History refresh passed overlapping, disjoint and replayed pages")
    }
}

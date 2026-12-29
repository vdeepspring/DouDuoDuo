import Foundation

/// 接口数据的解析放后台：推荐、评论、弹幕这些一份几十上百 KB，在主线程解会跟换条、滑动抢同一帧。
/// ⚠️ 等结果时会让出主线程，回来后别的操作可能已经改过状态：「这份还作不作数」要在解析之后再判断一次
enum DYDecode {
    private struct Box<T>: @unchecked Sendable { let value: T }

    static func json<T: Decodable>(_ type: T.Type, from data: Data) async throws -> T {
        try await Task.detached(priority: .userInitiated) { Box(value: try JSONDecoder().decode(T.self, from: data)) }.value.value
    }
}

import ThermikHelperShared

@MainActor protocol FanHelperClientProviding: AnyObject {
    var client: any FanHelperClient { get }
    var isReady: Bool { get }
    func refresh() async
}

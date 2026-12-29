import Foundation

/// Where a hosted app may reach. The answer is nowhere, unless the app's manifest names the host,
/// the owner has approved that host for that app in Lens, and the host is not on the list that
/// is always refused. The three are checked for the address asked for and again for every
/// redirect.
enum HostedNet {
    enum Refusal: Error, Equatable {
        case notAnAddress, notSecure, never(String), notInManifest(String), notApproved(String)

        var words: String {
            switch self {
            case .notAnAddress: "not an address an app may use"
            case .notSecure: "only https on its usual port is allowed"
            case .never(let host): "\(host) is on the list that is always refused"
            case .notInManifest(let host): "\(host) is not in the app's manifest"
            case .notApproved(let host): "\(host) has not been approved in Lens"
            }
        }
    }

    /// Whole top-level domains that are refused: China's, in Latin letters and in Chinese as they
    /// go over the wire, Hong Kong's and Macau's, and others run from China.
    static let deniedEndings: Set<String> = [
        "cn", "hk", "mo", "xn--j6w193g", "xn--mix891f", "xn--fiqs8s", "xn--fiqz9s", "xn--55qx5d", "xn--io0a7i", "xn--1qqw23a", "xn--xhq521b", "xn--zfr164b",
        "xn--45q11c", "xn--3ds443g", "xn--6qq986b3xl", "ren", "wang", "top",
    ]

    /// RayNeo, its owner TCL and that group's other names.
    static let deniedMakers: Set<String> = [
        "rayneo.com", "rayneo.cn", "rayneo.net", "rayneoglobal.com", "leiniao.com", "leiniaotech.com", "leiniaoxr.com",
        "ffalcon.com", "ffalcon.cn", "falcontech.com", "tcl.com", "tcl.net", "tclking.com", "tcloudfamily.com", "tclusa.com", "thundersoft.com",
    ]

    /// Chinese companies' clouds and services outside .cn.
    static let deniedClouds: Set<String> = [
        "aliyun.com", "aliyuncs.com", "alicdn.com", "alibaba.com", "alibabacloud.com", "alibabausercontent.com", "alipay.com", "taobao.com", "tmall.com",
        "tencent.com", "tencentcloud.com", "tencentcloudapi.com", "tencentcs.com", "myqcloud.com", "qcloud.com", "qq.com", "gtimg.com", "wechat.com", "weixin.com",
        "baidu.com", "baidubce.com", "bcebos.com", "bdstatic.com", "huawei.com", "huaweicloud.com", "myhuaweicloud.com", "hicloud.com", "hc-cdn.com",
        "bytedance.com", "bytedance.net", "volces.com", "volcengine.com", "byteplus.com", "bytepluses.com", "feishu.com", "larksuite.com", "douyin.com",
        "deepseek.com", "moonshot.ai", "minimax.io", "minimaxi.com", "bigmodel.com", "z.ai", "iflytek.com", "xfyun.com", "163.com", "126.net", "netease.com",
        "jd.com", "jdcloud.com", "xiaomi.com", "miui.com", "mi.com", "oppomobile.com", "vivo.com", "heytapmobi.com", "qiniu.com", "qiniucdn.com", "qbox.me",
        "upyun.com", "upaiyun.com", "ksyun.com", "ksyuncs.com", "ucloud.com", "wangsu.com", "chinanetcenter.com", "chinacache.com", "cdn20.com",
        "bilibili.com", "weibo.com", "sina.com", "sohu.com", "amap.com", "autonavi.com", "umeng.com", "jpush.io", "getui.com", "gitee.com", "leancloud.com",
        "agora.io", "tuya.com", "tuyacn.com", "tuyaus.com", "tuyaeu.com",
    ]

    /// Names refused wherever they stand between two dots, so that a new address of the maker's
    /// (`api.rayneo.example`) does not slip through.
    static let deniedLabels = ["rayneo", "leiniao", "ffalcon"]

    /// The host as it is compared: lower case, without the dot that may end it. `nil` for anything
    /// but a plain name in ASCII: no numbers standing for a machine, no user name, no odd letters.
    static func plainHost(_ raw: String) -> String? {
        var host = raw.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count >= 2, labels.allSatisfy({ label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }), let last = labels.last, last.utf8.contains(where: { (97...122).contains($0) }), !last.hasPrefix("0x") else { return nil }
        return host
    }

    /// Whether a host is refused whatever the manifest says and whoever approved it.
    static func isDenied(_ host: String) -> Bool {
        guard let host = plainHost(host) else { return true }
        let labels = host.split(separator: ".").map(String.init)
        if deniedEndings.contains(labels.last ?? "") { return true }
        if labels.contains(where: { label in deniedLabels.contains { label.contains($0) } || label == "tcl" }) { return true }
        // `a.b.c` is refused if `a.b.c`, `b.c` or `c` is listed. And a Chinese name used as an
        // ending in the middle, as in `example.com.cn`, ends in .cn already.
        for start in labels.indices {
            let ending = labels[start...].joined(separator: ".")
            if deniedMakers.contains(ending) || deniedClouds.contains(ending) { return true }
        }
        return false
    }

    /// The host of an address an app may reach, or why it may not.
    static func check(_ url: URL, manifest: Set<String>, approved: Set<String>) -> Result<String, Refusal> {
        // Read twice over: what URLSession will use must be what is judged here.
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true), let raw = parts.host, raw == url.host(percentEncoded: true),
              let host = plainHost(raw) else { return .failure(.notAnAddress) }
        guard parts.user == nil, parts.password == nil else { return .failure(.notAnAddress) }
        if isDenied(host) { return .failure(.never(host)) }
        guard parts.scheme?.lowercased() == "https", parts.port == nil || parts.port == 443 else { return .failure(.notSecure) }
        guard manifest.contains(host) else { return .failure(.notInManifest(host)) }
        guard approved.contains(host) else { return .failure(.notApproved(host)) }
        return .success(host)
    }
}

/// One app's way to the network. Nothing is kept between requests: no cookies, no cache, no
/// saved passwords. Every request and every refusal is written to the phone's log by host only.
final class HostedFetch: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    struct Request: Sendable {
        var url: String
        var method = "GET"
        var headers: [String: String] = [:]
        var body: Data?
    }

    struct Answer: Sendable {
        var status: Int
        var headers: [String: String]
        var body: Data
    }

    static let maxRequestBytes = 256 * 1024
    static let maxAnswerBytes = 1024 * 1024
    static let atOnce = 4

    private let app: String
    private let manifest: Set<String>
    private let approved: Set<String>
    private let note: @Sendable (String) -> Void
    private let session: URLSession
    private let lock = NSLock()
    private var underWay = 0
    private var refused: [Int: HostedNet.Refusal] = [:]

    /// `classes` stands in for the network in tests.
    init(app: String, manifest: Set<String>, approved: Set<String>, classes: [AnyClass]? = nil, note: @escaping @Sendable (String) -> Void) {
        (self.app, self.manifest, self.approved, self.note) = (app, manifest, approved, note)
        let setup = URLSessionConfiguration.ephemeral
        setup.httpCookieStorage = nil
        setup.httpShouldSetCookies = false
        setup.urlCache = nil
        setup.urlCredentialStorage = nil
        setup.timeoutIntervalForRequest = 20
        setup.timeoutIntervalForResource = 30
        setup.waitsForConnectivity = false
        if let classes { setup.protocolClasses = classes }
        session = URLSession(configuration: setup)
        super.init()
    }

    func close() { session.invalidateAndCancel() }

    func fetch(_ ask: Request) async throws -> Answer {
        guard ask.url.utf8.count <= 4096, let url = URL(string: ask.url) else { throw HostedNet.Refusal.notAnAddress }
        let host: String
        switch HostedNet.check(url, manifest: manifest, approved: approved) {
        case .success(let name): host = name
        case .failure(let refusal):
            note("app \(app): request refused, \(refusal.words)")
            throw refusal
        }
        guard (ask.body?.count ?? 0) <= Self.maxRequestBytes else { throw HostedCanvas.Problem(words: "the request is too large") }
        guard ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"].contains(ask.method) else { throw HostedCanvas.Problem(words: "that method is not allowed") }
        guard lock.withLock({ underWay < Self.atOnce ? { underWay += 1; return true }() : false }) else {
            throw HostedCanvas.Problem(words: "too many requests at once")
        }
        defer { lock.withLock { underWay -= 1 } }
        var request = URLRequest(url: url)
        request.httpMethod = ask.method
        request.httpBody = ask.body
        for (name, value) in ask.headers.prefix(32) {
            // The address is what decides where a request goes; these could say otherwise.
            guard !["host", "connection", "proxy-authorization", "transfer-encoding", "content-length"].contains(name.lowercased()) else { continue }
            request.setValue(value, forHTTPHeaderField: name)
        }
        note("app \(app): request to \(host)")
        let (bytes, response) = try await session.bytes(for: request, delegate: self)
        if let refusal = lock.withLock({ refused.removeValue(forKey: bytes.task.taskIdentifier) }) {
            bytes.task.cancel()
            throw refusal
        }
        guard let http = response as? HTTPURLResponse else { throw HostedNet.Refusal.notAnAddress }
        var body = Data()
        for try await byte in bytes {
            body.append(byte)
            guard body.count <= Self.maxAnswerBytes else {
                bytes.task.cancel()
                throw HostedCanvas.Problem(words: "the answer is over 1 MB")
            }
        }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields { headers["\(name)".lowercased()] = "\(value)" }
        headers["set-cookie"] = nil
        return Answer(status: http.statusCode, headers: headers, body: body)
    }

    /// Every step of a redirect is judged as if the app had asked for it.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url else { return nil }
        switch HostedNet.check(url, manifest: manifest, approved: approved) {
        case .success(let host):
            note("app \(app): redirected to \(host)")
            return request
        case .failure(let refusal):
            note("app \(app): redirect refused, \(refusal.words)")
            lock.withLock { refused[task.taskIdentifier] = refusal }
            return nil
        }
    }
}

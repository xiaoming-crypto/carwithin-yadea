import Foundation

final class UpdateStub: URLProtocol {
    static var responses: [String: (Int, Data)] = [:]
    static var requests: [String] = []
    static var capturedHeaders: [String: [String: String]] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.requests.append(url.absoluteString)
        Self.capturedHeaders[url.absoluteString] = request.allHTTPHeaderFields ?? [:]
        let (status, data) = Self.responses[url.absoluteString] ?? (404, Data())
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
struct UpdateSmoke {
    static func main() async throws {
        let base = "https://github.com/xiaoming-crypto/carwithin-yadea/releases/download/v1.0.1/"
        let api = "https://api.github.com/repos/xiaoming-crypto/carwithin-yadea/releases/latest"
        let assetAPI = "https://api.github.com/repos/xiaoming-crypto/carwithin-yadea/releases/assets/3"
        let checksum = String(repeating: "a", count: 64)
        var manifest: [String: Any] = ["schemaVersion": 1, "product": "CarWithin", "platform": "ios",
            "version": "1.0.1", "build": 13, "minimumOSVersion": "16.4", "releaseTag": "v1.0.1",
            "ipaName": "CarWithin.ipa", "size": 100, "sha256": checksum, "notes": "Short summary"]
        var release: [String: Any] = ["id": 1, "tag_name": "v1.0.1", "body": "Full release notes",
            "draft": false, "prerelease": false, "assets": [
                ["id": 2, "name": "CarWithin.ipa", "size": 100,
                 "browser_download_url": base + "CarWithin.ipa",
                 "url": "https://api.github.com/repos/xiaoming-crypto/carwithin-yadea/releases/assets/2"],
                ["id": 3, "name": "ios-update.json", "size": 800,
                 "browser_download_url": base + "ios-update.json",
                 "url": assetAPI]]]
        func publish(downloadBase: String = base, manifestAssetAPI: String = assetAPI) throws {
            UpdateStub.responses[api] = (200, try JSONSerialization.data(withJSONObject: release))
            let manifestData = try JSONSerialization.data(withJSONObject: manifest)
            UpdateStub.responses[downloadBase + "ios-update.json"] = (200, manifestData)
            UpdateStub.responses[manifestAssetAPI] = (200, manifestData)
        }
        try publish()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UpdateStub.self]
        let session = URLSession(configuration: configuration)

        // Unauthenticated 404 from private repo API raises authRequired.
        UpdateStub.responses[api] = (404, Data())
        let unauthService = AppReleaseService(session: session, token: nil)
        do { _ = try await unauthService.latest(); fatalError("Unauthenticated private 404 must throw authRequired") }
        catch ReleaseError.authRequired {}

        try publish()
        let service = AppReleaseService(session: session, token: nil)
        let latest = try await service.latest()
        assert(latest.update?.notes == "Short summary" && latest.body == "Full release notes")
        assert(latest.ipa?.sha256 == checksum)
        assert(latest.update?.localizedNotes(english: true) == "Short summary")
        manifest["notesEn"] = "English summary"
        try publish()
        let bilingual = try await service.latest()
        assert(bilingual.update?.localizedNotes(english: true) == "English summary")
        assert(bilingual.update?.localizedNotes(english: false) == "Short summary")
        manifest["notesEn"] = "  \n "
        try publish()
        let blankEnglish = try await service.latest()
        assert(blankEnglish.update?.localizedNotes(english: true) == "Short summary")
        manifest.removeValue(forKey: "notesEn")
        try publish()
        UpdateStub.requests.removeAll()
        _ = try await service.latest()
        let suite = "CarWithin.UpdateSmoke." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let policy = AppUpdatePolicy(defaults: defaults)
        assert(policy.shouldOffer(latest, installedBuild: 12))
        assert(!policy.shouldOffer(latest, installedBuild: 13))
        assert(!policy.shouldOffer(latest, installedBuild: 14))
        var lowerVersion = latest
        lowerVersion.update = IOSUpdateMetadata(schemaVersion: 1, product: "CarWithin", platform: "ios", version: "0.1.0",
            build: 14, minimumOSVersion: "16.4", releaseTag: "v0.1.0", ipaName: "CarWithin.ipa", size: 100, sha256: checksum, notes: "Test")
        assert(policy.shouldOffer(lowerVersion, installedBuild: 13), "Only build controls ordering")
        policy.ignore(latest)
        assert(!policy.shouldOffer(latest, installedBuild: 12))
        assert(policy.shouldOffer(lowerVersion, installedBuild: 12), "Ignoring build 13 must not hide build 14")
        policy.succeeded(now: 100_000)
        assert(!policy.shouldCheck(now: 100_001))
        assert(policy.shouldCheck(now: 100_000 + 86400))
        _ = try await service.latest()
        assert(UpdateStub.requests.filter { $0 == base + "ios-update.json" }.count == 2)
        _ = try await service.latestTag()
        assert(UpdateStub.requests.filter { $0 == base + "ios-update.json" }.count == 2, "Browsing history must not count as checking")

        // Token-authenticated flow downloads ios-update.json via asset.url and supports vX.Y.Z-bNNN tags.
        let buildTag = "v1.0.9-b21005"
        let buildBase = "https://github.com/xiaoming-crypto/carwithin-yadea/releases/download/\(buildTag)/"
        manifest["version"] = "1.0.9"
        manifest["build"] = 21005
        manifest["releaseTag"] = buildTag
        release["tag_name"] = buildTag
        release["assets"] = [
            ["id": 2, "name": "CarWithin.ipa", "size": 100,
             "browser_download_url": buildBase + "CarWithin.ipa",
             "url": "https://api.github.com/repos/xiaoming-crypto/carwithin-yadea/releases/assets/2"],
            ["id": 3, "name": "ios-update.json", "size": 800,
             "browser_download_url": buildBase + "ios-update.json",
             "url": assetAPI]]
        try publish(downloadBase: buildBase, manifestAssetAPI: assetAPI)
        let authedService = AppReleaseService(session: session, token: "test_token_123")
        let authedLatest = try await authedService.latest()
        assert(authedLatest.version == "1.0.9" && authedLatest.isStable)
        assert(authedLatest.ipa?.url?.absoluteString == "https://api.github.com/repos/xiaoming-crypto/carwithin-yadea/releases/assets/2")
        let assetHeaders = UpdateStub.capturedHeaders[assetAPI] ?? [:]
        assert(assetHeaders["Authorization"] == "Bearer test_token_123")
        assert(assetHeaders["Accept"] == "application/octet-stream")

        // Restore v1.0.1 for validation failure assertions.
        manifest["version"] = "1.0.1"
        manifest["build"] = 13
        manifest["releaseTag"] = "v1.0.1"
        release["tag_name"] = "v1.0.1"
        release["assets"] = [
            ["id": 2, "name": "CarWithin.ipa", "size": 100, "browser_download_url": base + "CarWithin.ipa"],
            ["id": 3, "name": "ios-update.json", "size": 800, "browser_download_url": base + "ios-update.json"]]
        manifest["product"] = "OtherApp"
        try publish()
        do { _ = try await service.latest(); fatalError("Foreign product accepted") }
        catch ReleaseError.invalid {}
        manifest["product"] = "CarWithin"
        manifest["size"] = 101
        try publish()
        do { _ = try await service.latest(); fatalError("Mismatched IPA size accepted") }
        catch ReleaseError.invalid {}
        release["assets"] = [["id": 2, "name": "CarWithin.ipa", "size": 100, "browser_download_url": base + "CarWithin.ipa"]]
        try publish()
        do { _ = try await service.latest(); fatalError("Missing manifest accepted") }
        catch ReleaseError.missingMetadata {}
        print("JSON discovery, private token auth, build-only ordering, ignore and fetch-count checks passed")
    }
}

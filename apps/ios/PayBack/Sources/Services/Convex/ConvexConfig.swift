import Foundation

/// Central configuration for Convex environments.
/// This allows for easy switching between development and production deployments.
enum ConvexEnvironment {
    case development
    case production

    /// The deployment URL for the Convex environment.
    var url: String {
        switch self {
        case .development:
            return "https://flippant-bobcat-304.convex.cloud"
        case .production:
            return "https://tacit-marmot-746.convex.cloud"
        }
    }
}

/// Helper struct to access the current Convex configuration.
struct ConvexConfig {
    #if DEBUG && targetEnvironment(simulator)
    static func purchaseAcceptanceURL(from data: Data, now: Date = Date()) -> String? {
        struct Target: Decodable {
            let deploymentUrl: String
            let deploymentId: Int
            let projectId: Int
            let reference: String
            let expiresAt: String
        }
        let utc = ISO8601DateFormatter()
        guard let target = try? JSONDecoder().decode(Target.self, from: data),
              target.projectId == 1494012, target.deploymentId > 0,
              target.reference == "angan:payback-13abc:dev/connected-purchases-acceptance",
              let expiry = utc.date(from: target.expiresAt),
              utc.string(from: expiry) == target.expiresAt, expiry > now,
              target.deploymentUrl.range(of: #"\Ahttps://[a-z0-9-]+\.convex\.cloud\z"#, options: .regularExpression) != nil,
              target.deploymentUrl != ConvexEnvironment.production.url,
              target.deploymentUrl != ConvexEnvironment.development.url else { return nil }
        return target.deploymentUrl
    }
    #endif

    /// The current environment, determined by AppConfig
    /// - Debug/Internal configs → development
    /// - Release config → production
    static var current: ConvexEnvironment {
        AppConfig.environment
    }

    /// The current active deployment URL.
    static var deploymentUrl: String {
        #if PAYBACK_PURCHASE_ACCEPTANCE
        #if !DEBUG || !targetEnvironment(simulator) || PAYBACK_CI_NO_CONVEX
        #error("Purchase provider acceptance requires the real Debug simulator app")
        #endif
        guard current == .development,
              Bundle.main.bundleIdentifier == "com.angansamadder.PayBack.purchase-acceptance",
              let file = Bundle.main.url(forResource: "PurchaseAcceptanceTarget", withExtension: "json"),
              let data = try? Data(contentsOf: file),
              let url = purchaseAcceptanceURL(from: data) else {
            preconditionFailure("Purchase acceptance needs a dedicated simulator build and a valid, unexpired development target.")
        }
        return url
        #else
        current.url
        #endif
    }
}

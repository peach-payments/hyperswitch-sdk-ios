//
//  Environment.swift
//  hyperswitch
//
//  Created by Kuntimaddi Manideep on 24/01/25.
//

import Foundation

enum SDKEnvironment {
    case PROD, SANDBOX

    /// Same rule as the JS core (GlobalVars.checkEnv) and Android (LogUtils):
    /// only a pk_prd_ key is production; anything else, including an empty key,
    /// is sandbox.
    static func getEnvironment(_ publishableKey: String) -> SDKEnvironment {
        return publishableKey.hasPrefix("pk_prd_") ? .PROD : .SANDBOX
    }

    /// Peach's SDK log endpoints; keep in step with the JS core's SdkEndpoints.res.
    static func loggingURL(for publishableKey: String) -> String {
        return getEnvironment(publishableKey) == .PROD
            ? "https://app.next.peachpayments.com/logs/sdk"
            : "https://app.sandbox-next.peachpayments.com/logs/sdk"
    }
}

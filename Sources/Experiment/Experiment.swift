//
//  Experiment.swift
//  Experiment
//
//  Copyright © 2020 Amplitude. All rights reserved.
//

import Foundation
import AnalyticsConnector

@objc public class Experiment : NSObject {
    
    private static var instancesLock = DispatchSemaphore(value: 1)
    private static var instances: [String: ExperimentClient] = [:]

    @objc public static func initialize(apiKey: String, config: ExperimentConfig) -> ExperimentClient {
        instancesLock.wait()
        defer { instancesLock.signal() }
        let instanceName = config.instanceName
        let instanceKey = "\(instanceName).\(apiKey)"
        let instance = instances[instanceKey]
        if (instance != nil) {
            return instance!
        }
        let storage = UserDefaultsStorage()
        let newInstance: ExperimentClient = DefaultExperimentClient(
            apiKey: apiKey,
            config: config,
            storage: storage
        )
        instances[instanceKey] = newInstance
        return newInstance
    }
    
    /// Initialize experiment with a built in integration with your Amplitude Analytics SDK.
    ///
    /// You *must* use Amplitude-iOS version v8.8.0+ for this integration to work.
    @objc public static func initializeWithAmplitudeAnalytics(apiKey: String, config: ExperimentConfig = ExperimentConfig()) -> ExperimentClient {
        instancesLock.wait()
        defer { instancesLock.signal() }
        let instanceName = config.instanceName
        let instanceKey = "\(instanceName).\(apiKey)"
        let connector = AnalyticsConnector.getInstance(instanceName)
        let instance = instances[instanceKey]
        if (instance != nil) {
            return instance!
        }
        let configBuilder = config.copyToBuilder()
        if config.userProvider == nil {
            configBuilder.userProvider(ConnectorUserProvider(identityStore: connector.identityStore))
        }
        if config.exposureTrackingProvider == nil {
            configBuilder.exposureTrackingProvider(ConnectorExposureTrackingProvider(eventBridge:  connector.eventBridge))
        }
        let storage = UserDefaultsStorage()
        let newInstance: ExperimentClient = DefaultExperimentClient(
            apiKey: apiKey,
            config: configBuilder.build(),
            storage: storage
        )
        instances[instanceKey] = newInstance
        if config.automaticFetchOnAmplitudeIdentityChange {
            connector.identityStore.addIdentityListener(key: "init") { (identity) in
                newInstance.fetch(user: ExperimentUser(), completion: nil)
            }
        }
        return newInstance
    }
}

internal struct ExperimentError: Error {
    let message: String
    init(_ msg: String) {
        self.message = msg
    }
}

internal struct FetchError: Error {
    let statusCode: Int
    let message: String
    let retryAfterMillis: Int?
    
    init(_ statusCode: Int, _ msg: String, retryAfterMillis: Int? = nil) {
        self.statusCode = statusCode
        self.message = msg
        self.retryAfterMillis = retryAfterMillis
    }

    static func retryAfterMillis(from response: HTTPURLResponse, now: Date = Date()) -> Int? {
        let header = response.allHeaderFields.first {
            String(describing: $0.key).caseInsensitiveCompare("Retry-After") == .orderedSame
        }?.value as? String
        guard response.statusCode == 429 || response.statusCode == 503,
              let value = header?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        if let seconds = Double(value), seconds.isFinite, seconds >= 0 {
            return milliseconds(seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else {
            return nil
        }
        return milliseconds(Swift.max(0, date.timeIntervalSince(now)))
    }

    private static func milliseconds(_ seconds: TimeInterval) -> Int {
        let value = ceil(seconds * 1000)
        return value >= Double(Int.max) ? Int.max : Int(value)
    }
}

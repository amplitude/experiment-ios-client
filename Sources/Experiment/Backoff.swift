//
//  Backoff.swift
//  Experiment
//
//  Created by Brian Giori on 6/23/21.
//
import AmplitudeCore
import Foundation

internal class Backoff {

    // Configuration
    private let attempts: Int
    private let min: Int
    private let max: Int
    private let scalar: Float
    private let logger: CoreLogger
    private let shouldRetry: (Error) -> Bool

    // Dispatch
    private let lock = DispatchSemaphore(value: 1)
    private let fetchQueue: DispatchQueue

    // State
    private var started: Bool = false
    private var cancelled: Bool = false
    private var fetchTask: URLSessionTask? = nil

    init(
        attempts: Int,
        min: Int,
        max: Int,
        scalar: Float,
        logger: any CoreLogger,
        shouldRetry: @escaping (Error) -> Bool = { _ in true },
        queue: DispatchQueue = DispatchQueue(label: "com.amplitude.experiment.backoff", qos: .default)
    ) {
        self.attempts = attempts
        self.min = min
        self.max = max
        self.scalar = scalar
        self.logger = logger
        self.shouldRetry = shouldRetry
        self.fetchQueue = queue
    }

    func start(
        initialError: Error,
        function: @escaping ( @escaping (Error?) -> Void) -> URLSessionTask?
    ) {
        lock.wait()
        defer { lock.signal() }
        if started {
            return
        }
        started = true
        self.backoff(attempt: 0, baseDelay: self.min, error: initialError, function: function)
    }

    func cancel() {
        self.fetchQueue.sync { [weak self] in
            guard let self = self else {
                return
            }
            if !self.cancelled {
                self.fetchTask?.cancel()
                self.cancelled = true
            }
        }
    }

    private func backoff(
        attempt: Int,
        baseDelay: Int,
        error: Error,
        function: @escaping ( @escaping (Error?) -> Void) -> URLSessionTask?
    ) {
        guard shouldRetry(error) else {
            return
        }
        let delay: Int
        if let retryAfter = (error as? FetchError)?.retryAfterMillis {
            guard retryAfter <= max else {
                return
            }
            delay = retryAfter
        } else {
            delay = Self.jitteredDelay(baseDelay, max: max)
        }
        fetchQueue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
            guard let self = self else {
                return
            }
            if self.cancelled {
                return
            }
            self.fetchTask = function() { error in
                guard let error = error else {
                    // Success
                    self.logger.log(message: "Retry success")
                    return
                }
                self.logger.log(message: "Retry failure")
                // Retry the request function
                let nextAttempt = attempt + 1
                if nextAttempt < self.attempts {
                    let nextDelay = Int(Swift.min(Float(baseDelay) * self.scalar, Float(self.max)))
                    self.backoff(attempt: nextAttempt, baseDelay: nextDelay, error: error, function: function)
                }
            }
        }
    }

    internal static func jitteredDelay(_ baseDelay: Int, max: Int, randomUnit: Double = Double.random(in: 0...1)) -> Int {
        let multiplier = 0.8 + 0.4 * randomUnit
        return Swift.min(Int(Double(baseDelay) * multiplier), max)
    }
}

import Foundation

// Each transfer owns one task, one delegate lane and one output handle. A
// cancelled request drains the delegate before relinquishing the store lock.
final class FishStoreTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let output: FileHandle
  private let offset: Int64
  private let size: Int64
  private let permits: (URL) -> Bool
  private let onBytes: (Int64) -> Void
  private let finished = DispatchSemaphore(value: 0)
  private var decisionError: Error?
  private var resultError: Error?
  private var received: Int64 = 0
  private var lastProgress = ContinuousClock.now

  init(output: FileHandle, offset: Int64, size: Int64, permits: @escaping (URL) -> Bool,
       onBytes: @escaping (Int64) -> Void) {
    self.output = output
    self.offset = offset
    self.size = size
    self.permits = permits
    self.onBytes = onBytes
  }

  func download(_ url: URL, cancellation: FishStoreCancellation) throws {
    try cancellation.check()
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.urlCredentialStorage = nil
    configuration.httpCookieStorage = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.timeoutIntervalForRequest = 60
    configuration.timeoutIntervalForResource = 12 * 60 * 60
    let delegateQueue = OperationQueue()
    delegateQueue.maxConcurrentOperationCount = 1
    delegateQueue.qualityOfService = .utility
    let session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
    defer { session.finishTasksAndInvalidate() }
    var request = URLRequest(url: url)
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    if offset > 0 {
      request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
    }
    let task = session.dataTask(with: request)
    task.resume()
    while finished.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
      if cancellation.isCancelled { task.cancel() }
    }
    try output.synchronize()
    try cancellation.check()
    if let resultError { throw resultError }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection
    response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    guard let url = request.url, permits(url) else {
      decisionError = FishStoreError.transfer("The model server redirected to an unsupported URL.")
      completionHandler(nil)
      return
    }
    var redirected = request
    redirected.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    if offset > 0 { redirected.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
    completionHandler(redirected)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    let http = response as? HTTPURLResponse
    let encoding = http?.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
    let expectedRange = "bytes \(offset)-\(size - 1)/\(size)"
    let correctRange = offset == 0 ? http?.statusCode == 200 :
      http?.statusCode == 206 && http?.value(forHTTPHeaderField: "Content-Range") == expectedRange
    let length = response.expectedContentLength
    guard decisionError == nil, correctRange, encoding == "identity",
          length == -1 || length == size - offset else {
      decisionError = decisionError ?? FishStoreError.transfer(
        "The model server returned an unexpected status, byte range or length. Retry on a working connection.")
      completionHandler(.cancel)
      return
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard decisionError == nil else { return }
    do {
      guard Int64(data.count) <= size - offset - received else {
        throw FishStoreError.transfer("The model server sent more bytes than the pinned file allows.")
      }
      try output.write(contentsOf: data)
      received += Int64(data.count)
      if lastProgress.duration(to: .now) >= .milliseconds(200) || received == size - offset {
        lastProgress = .now
        onBytes(received)
      }
    } catch {
      decisionError = error
      dataTask.cancel()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    resultError = decisionError ?? error
    if resultError == nil, received != size - offset {
      resultError = FishStoreError.transfer("The model response ended early. Retry to resume the saved partial file.")
    }
    finished.signal()
  }
}

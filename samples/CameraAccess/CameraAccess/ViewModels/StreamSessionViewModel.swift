/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under the license found in the
 * LICENSE file in the root directory of this source tree.
 */

//
// StreamSessionViewModel.swift
//
// Core view model demonstrating video streaming from Meta wearable devices using the DAT SDK.
// This class showcases the key streaming patterns: device selection, session management,
// video frame handling, photo capture, and error handling.
//

import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import MWDATCamera
import MWDATCore
import SwiftUI
import VideoToolbox

enum StreamingStatus {
  case streaming
  case waiting
  case stopped
}

enum StreamingMode {
  case glasses
  case iPhone
}

@MainActor
class StreamSessionViewModel: ObservableObject {
  @Published var currentVideoFrame: UIImage?
  @Published var hasReceivedFirstFrame: Bool = false
  @Published var streamingStatus: StreamingStatus = .stopped
  @Published var showError: Bool = false
  @Published var errorMessage: String = ""
  @Published var hasActiveDevice: Bool = false
  @Published var streamingMode: StreamingMode = .glasses
  @Published var selectedResolution: StreamingResolution = .high

  var isStreaming: Bool {
    streamingStatus != .stopped
  }

  var resolutionLabel: String {
    switch selectedResolution {
    case .low: return "360x640"
    case .medium: return "504x896"
    case .high: return "720x1280"
    @unknown default: return "Unknown"
    }
  }

  // Photo capture properties
  @Published var capturedPhoto: UIImage?
  @Published var showPhotoPreview: Bool = false

  // Gemini Live integration
  var geminiSessionVM: GeminiSessionViewModel?

  // DAT 0.9 splits the old StreamSession into a DeviceSession (the connection
  // to the glasses) and a Camera whose `stream` carries the video. Both are nil
  // when the Wearables SDK is unavailable; the iPhone camera path never uses them.
  private var deviceSession: DeviceSession?
  private var camera: Camera?
  // Set when the user asked to stream; the session observer adds the camera as
  // soon as the session reaches `.started` (a camera needs a started session).
  private var wantsStream: Bool = false
  private var sessionStateListenerToken: AnyListenerToken?
  // Listener tokens are used to manage DAT SDK event subscriptions
  private var stateListenerToken: AnyListenerToken?
  private var videoFrameListenerToken: AnyListenerToken?
  private var errorListenerToken: AnyListenerToken?
  private var photoDataListenerToken: AnyListenerToken?
  private let wearables: WearablesInterface?
  private let deviceSelector: AutoDeviceSelector?
  private var deviceMonitorTask: Task<Void, Never>?
  private var iPhoneCameraManager: IPhoneCameraManager?

  /// Non-nil in iPhone mode: lets the view draw an AVCaptureVideoPreviewLayer
  /// off the live session instead of upscaling the converted frames.
  var iPhoneCaptureSession: AVCaptureSession? { iPhoneCameraManager?.session }

  /// Shown while pinching, and reset when the camera stops.
  @Published var iPhoneZoom: CGFloat = 1
  /// Zoom when the current pinch began; a magnification gesture reports scale
  /// relative to its own start, not to the last committed value.
  private var zoomAtGestureStart: CGFloat = 1

  var maxIPhoneZoom: CGFloat { iPhoneCameraManager?.maxAvailableZoom ?? 1 }

  func beginIPhoneZoomGesture() {
    zoomAtGestureStart = iPhoneZoom
  }

  func updateIPhoneZoom(scale: CGFloat) {
    guard let camera = iPhoneCameraManager else { return }
    let target = min(max(zoomAtGestureStart * scale, 1), camera.maxAvailableZoom)
    iPhoneZoom = target
    camera.setZoom(target)
  }

  // CPU-based CIContext for rendering decoded pixel buffers in background
  private let cpuCIContext = CIContext(options: [.useSoftwareRenderer: true])
  // VideoDecoder for decompressing HEVC/H.264 frames in background
  private let videoDecoder = VideoDecoder()
  private var backgroundFrameCount = 0
  private var bgDiagLogged = false

  init(wearables: WearablesInterface?) {
    self.wearables = wearables

    if let wearables {
      // Let the SDK auto-select from available devices
      let selector = AutoDeviceSelector(wearables: wearables)
      self.deviceSelector = selector

      // Monitor device availability
      deviceMonitorTask = Task { @MainActor in
        for await device in selector.activeDeviceStream() {
          self.hasActiveDevice = device != nil
        }
      }
    } else {
      self.deviceSelector = nil
    }

    setupVideoDecoder()
  }

  private func setupVideoDecoder() {
    videoDecoder.setFrameCallback { [weak self] decodedFrame in
      Task { @MainActor [weak self] in
        guard let self else { return }
        let pixelBuffer = decodedFrame.pixelBuffer
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        if let cgImage = self.cpuCIContext.createCGImage(ciImage, from: rect) {
          let image = UIImage(cgImage: cgImage)
          self.geminiSessionVM?.sendVideoFrameIfThrottled(image: image)
          if self.backgroundFrameCount <= 5 || self.backgroundFrameCount % 120 == 0 {
            NSLog("[Stream] Background frame #%d decoded and forwarded (%dx%d)",
                  self.backgroundFrameCount, width, height)
          }
        }
      }
    }
  }

  /// Store the resolution for the next stream. In DAT 0.9 the config is applied
  /// when the camera is added, so this only takes effect when not streaming.
  func updateResolution(_ resolution: StreamingResolution) {
    guard !isStreaming else { return }
    selectedResolution = resolution
    NSLog("[Stream] Resolution changed to %@", resolutionLabel)
  }

  private func streamConfig() -> StreamConfiguration {
    // 720x1280 by default: at lower tiers printed text is too small to read.
    StreamConfiguration(
      videoCodec: VideoCodec.raw,
      resolution: selectedResolution,
      frameRate: 24)
  }

  private func observeSession(_ session: DeviceSession) {
    sessionStateListenerToken = session.statePublisher.listen { [weak self] state in
      Task { @MainActor [weak self] in
        self?.handleSessionState(state)
      }
    }
  }

  private func handleSessionState(_ state: DeviceSessionState) {
    switch state {
    case .started:
      if wantsStream, camera == nil {
        beginStream()
      }
    case .idle, .stopped:
      camera = nil
      deviceSession = nil
      wantsStream = false
      currentVideoFrame = nil
      streamingStatus = .stopped
    case .starting, .stopping, .paused:
      streamingStatus = .waiting
    }
  }

  /// Adds a camera to the started session, wires its listeners, then starts it.
  private func beginStream() {
    guard let session = deviceSession, session.state == .started else { return }
    do {
      guard let newCamera = try session.addCamera(config: streamConfig()) else {
        showError("Could not start the glasses camera. Please try again.")
        return
      }
      camera = newCamera
      attachListeners(to: newCamera.stream)
      newCamera.stream.start()
    } catch {
      camera = nil
      showError("Could not start the glasses camera: \(error)")
    }
  }

  private func attachListeners(to stream: MWDATCamera.Stream) {
    // Subscribe to stream state changes using the DAT SDK listener pattern
    stateListenerToken = stream.statePublisher.listen { [weak self] state in
      Task { @MainActor [weak self] in
        self?.updateStatusFromState(state)
      }
    }

    // Subscribe to video frames from the device camera
    // This callback fires whether the app is in the foreground or background,
    // enabling continuous streaming even when the screen is locked.
    videoFrameListenerToken = stream.videoFramePublisher.listen { [weak self] videoFrame in
      Task { @MainActor [weak self] in
        guard let self else { return }

        let isInBackground = UIApplication.shared.applicationState == .background

        if !isInBackground {
          self.backgroundFrameCount = 0
          self.bgDiagLogged = false
          if let image = videoFrame.makeUIImage() {
            self.currentVideoFrame = image
            if !self.hasReceivedFirstFrame {
              self.hasReceivedFirstFrame = true
            }
            self.geminiSessionVM?.sendVideoFrameIfThrottled(image: image)
          }
        } else {
          // In background: makeUIImage() uses VideoToolbox GPU rendering which iOS suspends.
          // Instead, use our VideoDecoder (VTDecompressionSession) to decode compressed
          // frames into pixel buffers, then convert via CPU CIContext.
          self.backgroundFrameCount += 1

          let sampleBuffer = videoFrame.sampleBuffer
          let hasCompressedData = CMSampleBufferGetDataBuffer(sampleBuffer) != nil

          if hasCompressedData {
            // Compressed frame (HEVC/H.264) - decode via VTDecompressionSession
            do {
              try self.videoDecoder.decode(sampleBuffer)
            } catch {
              if self.backgroundFrameCount <= 5 || self.backgroundFrameCount % 120 == 0 {
                NSLog("[Stream] Background frame #%d decode error: %@",
                      self.backgroundFrameCount, String(describing: error))
              }
            }
          } else if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            // Raw pixel buffer - convert directly via CPU CIContext
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            if let cgImage = self.cpuCIContext.createCGImage(ciImage, from: rect) {
              let image = UIImage(cgImage: cgImage)
              self.geminiSessionVM?.sendVideoFrameIfThrottled(image: image)
            }
            self.videoDecoder.invalidateSession()
          }
        }
      }
    }

    // Subscribe to streaming errors
    errorListenerToken = stream.errorPublisher.listen { [weak self] error in
      Task { @MainActor [weak self] in
        guard let self else { return }
        // Suppress device-not-found errors when user hasn't started streaming yet
        if self.streamingStatus == .stopped {
          if case .deviceNotConnected = error { return }
          if case .deviceNotFound = error { return }
        }
        let newErrorMessage = formatStreamingError(error)
        if newErrorMessage != self.errorMessage {
          showError(newErrorMessage)
        }
      }
    }

    // Subscribe to photo capture events
    photoDataListenerToken = stream.photoDataPublisher.listen { [weak self] photoData in
      Task { @MainActor [weak self] in
        guard let self else { return }
        guard let uiImage = UIImage(data: photoData.data) else { return }
        // An agent-initiated capture is answering a question, not something the
        // user asked to see -- deliver it and stay out of the way.
        if let waiting = self.pendingStillContinuation {
          self.pendingStillContinuation = nil
          waiting.resume(returning: uiImage)
          return
        }
        self.capturedPhoto = uiImage
        self.showPhotoPreview = true
      }
    }
  }

  func handleStartStreaming() async {
    guard let wearables else {
      showError("The glasses SDK is not available on this device.")
      return
    }
    let permission = Permission.camera
    do {
      let status = try await wearables.checkPermissionStatus(permission)
      if status == .granted {
        await startSession()
        return
      }
      let requestStatus = try await wearables.requestPermission(permission)
      if requestStatus == .granted {
        await startSession()
        return
      }
      showError("Permission denied")
    } catch {
      showError("Permission error: \(error.description)")
    }
  }

  /// Creates and starts the DeviceSession; the camera is added once it is `.started`.
  func startSession() async {
    guard let wearables, let deviceSelector else {
      showError("The glasses SDK is not available on this device.")
      return
    }
    wantsStream = true
    if let deviceSession {
      if deviceSession.state == .started, camera == nil {
        beginStream()
      }
      return
    }
    do {
      let session = try wearables.createSession(deviceSelector: deviceSelector)
      deviceSession = session
      observeSession(session)
      streamingStatus = .waiting
      try session.start()
    } catch {
      wantsStream = false
      deviceSession = nil
      streamingStatus = .stopped
      if case .noEligibleDevice = error {
        showError("Glasses not found. Make sure they are on, open and connected in Meta AI.")
      } else if case .datAppOnTheGlassesUpdateRequired = error {
        showError("The glasses need an update. Open Meta AI and update them.")
      } else {
        showError("Could not connect to the glasses: \(error)")
      }
    }
  }

  private func showError(_ message: String) {
    errorMessage = message
    showError = true
  }

  func stopSession() async {
    if streamingMode == .iPhone {
      stopIPhoneSession()
      return
    }
    wantsStream = false
    camera?.stop()
    deviceSession?.stop()
  }

  // MARK: - iPhone Camera Mode

  func handleStartIPhone() async {
    let granted = await IPhoneCameraManager.requestPermission()
    if granted {
      startIPhoneSession()
    } else {
      showError("Camera permission denied. Please grant access in Settings.")
    }
  }

  private func startIPhoneSession() {
    streamingMode = .iPhone
    let camera = IPhoneCameraManager()
    camera.onFrameCaptured = { [weak self] image in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.currentVideoFrame = image
        if !self.hasReceivedFirstFrame {
          self.hasReceivedFirstFrame = true
        }
        self.geminiSessionVM?.sendVideoFrameIfThrottled(image: image)
      }
    }
    camera.start()
    iPhoneCameraManager = camera
    streamingStatus = .streaming
    NSLog("[Stream] iPhone camera mode started")
  }

  private func stopIPhoneSession() {
    iPhoneCameraManager?.stop()
    iPhoneCameraManager = nil
    currentVideoFrame = nil
    hasReceivedFirstFrame = false
    streamingStatus = .stopped
    streamingMode = .glasses
    NSLog("[Stream] iPhone camera mode stopped")
  }

  func dismissError() {
    showError = false
    errorMessage = ""
  }

  func capturePhoto() {
    _ = camera?.stream.capturePhoto(format: .jpeg)
  }

  private var pendingStillContinuation: CheckedContinuation<UIImage?, Never>?

  /// Full-resolution still for the model to read, rather than a downscaled
  /// stream frame. Returns nil if the capture fails or the glasses never answer;
  /// a hung continuation would leave a tool call outstanding forever.
  func captureStillForAgent(timeout: TimeInterval = 6) async -> UIImage? {
    // Phone mode: the converted frame is already 1920x1080 off the same sensor
    // the preview shows, so it is the sharp still -- no photo round-trip needed.
    if streamingMode == .iPhone { return currentVideoFrame }
    guard let stream = camera?.stream else { return nil }
    if pendingStillContinuation != nil { return nil }

    let image = await withCheckedContinuation { (cont: CheckedContinuation<UIImage?, Never>) in
      pendingStillContinuation = cont
      guard stream.capturePhoto(format: .jpeg) else {
        pendingStillContinuation = nil
        cont.resume(returning: nil)
        return
      }
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
        if let stale = self.pendingStillContinuation {
          self.pendingStillContinuation = nil
          stale.resume(returning: nil)
        }
      }
    }
    return image
  }

  func dismissPhotoPreview() {
    showPhotoPreview = false
    capturedPhoto = nil
  }

  private func updateStatusFromState(_ state: StreamState) {
    switch state {
    case .stopped:
      currentVideoFrame = nil
      streamingStatus = .stopped
    case .waitingForDevice, .starting, .stopping, .paused:
      streamingStatus = .waiting
    case .streaming:
      streamingStatus = .streaming
    }
  }

  private func formatStreamingError(_ error: StreamError) -> String {
    switch error {
    case .internalError:
      return "An internal error occurred. Please try again."
    case .deviceNotFound:
      return "Device not found. Please ensure your device is connected."
    case .deviceNotConnected:
      return "Device not connected. Please check your connection and try again."
    case .timeout:
      return "The operation timed out. Please try again."
    case .videoStreamingError:
      return "Video streaming failed. Please try again."
    case .permissionDenied:
      return "Camera permission denied. Please grant permission in Settings."
    case .hingesClosed:
      return "The hinges on the glasses were closed. Please open the hinges and try again."
    case .thermalCritical, .thermalEmergency:
      return "The glasses are too hot. Let them cool down and try again."
    case .batteryCritical, .peakPowerShutdown:
      return "The glasses battery is too low. Please charge them."
    case .photoCaptureFailed:
      return "Photo capture failed. Please try again."
    @unknown default:
      return "An unknown streaming error occurred."
    }
  }
}

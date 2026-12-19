//
//  ImageBinder.swift
//  Kingfisher
//
//  Created by onevcat on 2019/06/27.
//
//  Copyright (c) 2019 Wei Wang <onevcat@gmail.com>
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in
//  all copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
//  THE SOFTWARE.

// No `#if canImport(SwiftUI) && canImport(Combine)` gate any more: every platform this
// fork supports has SwiftUI (Android through SkipSwiftUI), and skipstone's bridge
// generator silently drops a file whose top-level `#if` it cannot evaluate — which left
// `KFImageRenderer` without the Kotlin glue its `@State` needs, so `KFImage` rendered
// nothing at all on Android. Only `import Combine` is still conditional.
import SwiftUI
#if !os(Android)
import Combine
#endif

/// `ObservableObject` is Combine's, which Android does not have. The binder there is
/// `@Observable` instead and needs no protocol, so this is an empty marker.
#if os(Android)
protocol KFObservableObject: AnyObject {}
#else
typealias KFObservableObject = ObservableObject
#endif

extension Progress {
    /// `Progress()` is Darwin-only; swift-corelibs-foundation requires a count.
    static var kfNew: Progress {
        #if os(Android)
        Progress(totalUnitCount: 0)
        #else
        Progress()
        #endif
    }
}

extension KFImage {

    /// Represents a binder for `KFImage`. It takes responsibility as an `ObjectBinding` and performs
    /// image downloading and progress reporting based on `KingfisherManager`.
    ///
    /// Android has no Combine, hence no `ObservableObject`: there the binder is
    /// `@Observable` and `KFImageRenderer` holds it in a `@State` instead of a
    /// `@StateObject`.
    @MainActor
    #if os(Android)
    @Observable
    #endif
    class ImageBinder: KFObservableObject {
        
        init() {}

        #if !os(Android)
        /// Takes the image from the memory cache, if it can be shown at once. Only the first call does something.
        ///
        /// Call it in the body of the view, before the body reads the binder. Then the first render pass shows the
        /// image instead of the placeholder, and the layout does not change when the view appears.
        ///
        /// SwiftUI creates the view value again in each update of the parent, but keeps the binder of the first value.
        /// Thus, the memory cache is not used in the initializer. Otherwise each update would apply the image modifier
        /// again and extend the expiration of the cached image, for a binder that SwiftUI discards.
        ///
        /// Not on Android, where `imageHolder` already draws a memory hit in the frame that asks for it.
        func loadFromMemoryCacheIfNeeded<HoldingView: KFImageHoldingView>(
            context: Context<HoldingView>
        ) where HoldingView: Sendable {
            guard !memoryCacheChecked else { return }
            memoryCacheChecked = true
            guard context.loadMemoryCacheSynchronously,
                  !loadingOrSucceeded,
                  let source = context.source,
                  // A transition forced for a cached image needs the normal flow to animate the image in.
                  !context.shouldApplyFade(cacheType: .memory),
                  let result = KingfisherManager.shared.retrieveImageInMemoryCacheSynchronously(
                    with: source, options: context.options
                  )
            else {
                return
            }
            // Set the storage directly. SwiftUI does not allow a change event while it updates the view, and the body
            // reads the new values after this call. `usesFailureImage` keeps `false`, which is correct for a retrieved
            // image.
            _loadedImage = result.image
            loaded = true
            pendingMemoryCacheResult = result
        }
        #endif

        /// `objectWillChange.send()`, or nothing at all under Observation — where
        /// writing an observed property *is* the notification.
        private func notifyChange() {
            #if !os(Android)
            objectWillChange.send()
            #endif
        }

        var downloadTask: DownloadTask?
        private var loading = false
        private var isPriorityReduced = false

        /// Identifies the current loading. Each `start(context:)` changes it, so a result that arrives after the binder
        /// was restarted (for example, the late cancellation of a loading whose async request modifier was pending)
        /// cannot change the state of the later loading.
        private var loadingGeneration = 0

        var loadingOrSucceeded: Bool {
            return loading || loadedImage != nil
        }

        // Not `@Published`: `markLoaded(sendChangeEvent:)` decides whether a change of this value sends a change
        // event, and `loadFromMemoryCacheIfNeeded(context:)` sets it while SwiftUI updates the view.
        private(set) var loaded = false

        private(set) var animating = false

        /// The animation the load transition should run under, on platforms where the
        /// renderer applies it rather than the binder. See ``applyingAnimation(_:_:)``.
        private(set) var loadAnimation: Animation? = nil

        /// Runs `changes` under `animation`.
        ///
        /// SkipUI's `withAnimation` marks the whole Compose frame, so an image fading in
        /// would animate every unrelated list on screen — and their `scrollTo`. On
        /// Android the animation is therefore handed to `KFImageRenderer`, which applies
        /// it with `.animation(_:value:)` keyed on `loaded`.
        private func applyingAnimation(_ animation: Animation, _ changes: () -> Void) {
            #if os(Android)
            loadAnimation = animation
            changes()
            #else
            withAnimation(animation, changes)
            #endif
        }

        #if os(Android)
        /// What the rendered image actually draws on Android, read in Compose's **draw**
        /// phase.
        ///
        /// A SwiftUI `Image` is a value, so the bitmap in it can only reach the screen
        /// through a recomposition — and `onAppear`, where the load starts, compiles to a
        /// Compose `SideEffect`, which runs after the composition it belongs to has been
        /// applied. An image the memory cache already holds therefore missed its own first
        /// frame. Writing to the holder repaints without recomposing, so the bitmap is
        /// painted in whichever frame it arrives in, and the image node — composed from the
        /// first pass, drawing nothing until this is set — never has to be swapped in for
        /// the placeholder. Same shape as Coil's `AsyncImagePainter`.
        let imageHolder = ImageHolder()
        #endif

        #if os(Android)
        private(set) var loadedImage: KFCrossPlatformImage? = nil { willSet { notifyChange() } }
        #else
        private var _loadedImage: KFCrossPlatformImage? = nil
        private(set) var loadedImage: KFCrossPlatformImage? {
            get { _loadedImage }
            set {
                notifyChange()
                _loadedImage = newValue
            }
        }
        #endif
        var failureView: (() -> AnyView)? = nil { willSet { notifyChange() } }
        var progress: Progress = .kfNew

        /// Whether `loadFromMemoryCacheIfNeeded(context:)` was called.
        private var memoryCacheChecked = false

        /// The result of the memory cache hit in `loadFromMemoryCacheIfNeeded(context:)`, which is not reported to
        /// `onSuccess` yet.
        private var pendingMemoryCacheResult: RetrieveImageResult?

        /// Whether the current `loadedImage` is the fallback supplied by the deprecated `onFailureImage`, instead of
        /// an image retrieved from the cache or the network.
        private(set) var usesFailureImage = false

        /// Sets `loadedImage` together with where that image came from.
        ///
        /// A cancelled request can still deliver its failure after a restarted load has begun, so the two values have
        /// to change as a pair. Otherwise the provenance outlives the image it described, and a retrieved image ends
        /// up reported as a fallback. Except for the memory cache hit in `loadFromMemoryCacheIfNeeded(context:)`, going
        /// through here is the only way to set the image, so no assignment site can leave the two out of step. It also
        /// covers the change event, since `loadedImage` sends it.
        ///
        /// On Android it also mirrors the image into ``imageHolder``. Deliberately not a `didSet`
        /// on the property: the class is `@Observable` there and the macro rewrites stored
        /// properties, so an observer on one is not something to depend on.
        func setLoadedImage(_ image: KFCrossPlatformImage?, isFailureImage: Bool = false) {
            usesFailureImage = isFailureImage
            loadedImage = image
            #if os(Android)
            imageHolder.setImage(image)
            #endif
        }

        /// Reports the result of the memory cache hit in `loadFromMemoryCacheIfNeeded(context:)` to `onSuccess`, if it
        /// is not reported yet.
        ///
        /// The placeholder is not shown for this result, so its `onAppear` does not start a loading that reports it.
        func reportPendingMemoryCacheResult<HoldingView: KFImageHoldingView>(
            context: Context<HoldingView>
        ) where HoldingView: Sendable {
            guard let result = pendingMemoryCacheResult else { return }
            pendingMemoryCacheResult = nil
            CallbackQueueMain.async {
                context.onSuccessDelegate.call(result)
            }
        }

        func markLoading() {
            loading = true
        }

        func markLoaded(sendChangeEvent: Bool) {
            loaded = true
            if sendChangeEvent {
                notifyChange()
            }
        }

        func start<HoldingView: KFImageHoldingView>(context: Context<HoldingView>) where HoldingView: Sendable {
            guard let source = context.source else {
                CallbackQueueMain.currentOrAsync {
                    context.onFailureDelegate.call(KingfisherError.imageSettingError(reason: .emptySource))
                    if let view = context.failureView {
                        self.failureView = view
                    } else if let image = context.options.onFailureImage {
                        self.setLoadedImage(image, isFailureImage: true)
                    }
                    self.loading = false
                    self.markLoaded(sendChangeEvent: false)
                }
                return
            }

            loading = true
            isPriorityReduced = false
            loadingGeneration &+= 1
            let generation = loadingGeneration

            progress = .kfNew
            downloadTask = nil
            let task = KingfisherManager.shared
                .retrieveImage(
                    with: source,
                    options: context.options,
                    progressBlock: { [weak self] size, total in
                        guard let self else { return }
                        self.updateProgress(downloaded: size, total: total)
                        context.onProgressDelegate.call((size, total))
                    },
                    downloadTaskUpdated: { [weak self] task in
                        // A retry or an alternative source starts a new task. Keep it, so that `cancel()` and the
                        // priority changes reach the download that is running.
                        CallbackQueueMain.currentOrAsync { [weak self] in
                            guard let self, self.loadingGeneration == generation else { return }
                            self.downloadTask = task
                            #if !os(Android)
                            if self.isPriorityReduced {
                                task?.setPriority(URLSessionTask.lowPriority)
                            }
                            #endif
                        }
                    },
                    progressiveImageSetter: { [weak self] image in
                        CallbackQueueMain.currentOrAsync { [weak self] in
                            guard let self, self.loadingGeneration == generation else { return }
                            self.markLoaded(sendChangeEvent: true)
                            self.setLoadedImage(image)
                        }
                    },
                    completionHandler: { [weak self] result in
                        @Sendable func forwardResultOnly() {
                            CallbackQueueMain.async {
                                switch result {
                                case .success(let value):
                                    context.onSuccessDelegate.call(value)
                                case .failure(let error):
                                    context.onFailureDelegate.call(error)
                                }
                            }
                        }

                        guard let self else {
                            forwardResultOnly()
                            return
                        }

                        CallbackQueueMain.currentOrAsync {
                            // A loading replaced by a restart still reports its result to the delegates, but the binder
                            // state now belongs to the later loading.
                            guard self.loadingGeneration == generation else {
                                forwardResultOnly()
                                return
                            }
                            self.downloadTask = nil
                            self.loading = false

                            switch result {
                            case .success(let value):
                                if context.swiftUITransition != nil,
                                   context.shouldApplyFade(cacheType: value.cacheType) {
                                    // Apply SwiftUI loadTransition with custom animation (higher priority than fade)
                                    self.animating = true
                                    self.setLoadedImage(value.image)

                                    let animation = context.swiftUIAnimation ?? .default
                                    CallbackQueueMain.async {
                                        self.applyingAnimation(animation) {
                                            self.markLoaded(sendChangeEvent: true)
                                        }
                                        self.animating = false
                                        context.onSuccessDelegate.call(value)
                                    }
                                } else if let fadeDuration = context.fadeTransitionDuration(cacheType: value.cacheType) {
                                    self.animating = true
                                    self.setLoadedImage(value.image)

                                    let animation = Animation.linear(duration: fadeDuration)
                                    CallbackQueueMain.async {
                                        self.applyingAnimation(animation) {
                                            // Trigger the view render to apply the animation.
                                            self.markLoaded(sendChangeEvent: true)
                                        }
                                        self.animating = false
                                        context.onSuccessDelegate.call(value)
                                    }
                                } else {
                                    self.markLoaded(sendChangeEvent: false)
                                    self.setLoadedImage(value.image)

                                    CallbackQueueMain.async {
                                        context.onSuccessDelegate.call(value)
                                    }
                                }
                            case .failure(let error):
                                if let view = context.failureView {
                                    self.failureView = view
                                } else if let image = context.options.onFailureImage {
                                    self.setLoadedImage(image, isFailureImage: true)
                                }
                                self.markLoaded(sendChangeEvent: false)

                                CallbackQueueMain.async {
                                    context.onFailureDelegate.call(error)
                                }
                            }
                        }
                })
            // A source that fails at once can start an alternative source before `retrieveImage` returns. Its task is
            // already reported through `downloadTaskUpdated`, so the returned value must not replace it.
            if loadingGeneration == generation, loading, downloadTask == nil {
                downloadTask = task
            }
        }
        
        private func updateProgress(downloaded: Int64, total: Int64) {
            #if os(Android)
            // A new instance, not a mutation: under Observation only a write to the
            // stored property is seen, so changing the reference's fields would never
            // recompose the placeholder that reads it.
            let updated = Progress(totalUnitCount: total)
            updated.completedUnitCount = downloaded
            progress = updated
            #else
            progress.totalUnitCount = total
            progress.completedUnitCount = downloaded
            notifyChange()
            #endif
        }

        /// Cancels the download task if it is in progress.
        func cancel() {
            downloadTask?.cancel()
            downloadTask = nil
            loading = false
        }
        
        /// Restores the original download task priority if it is in progress.
        ///
        /// A no-op on Android, whose downloader replaces the transport and so has no
        /// `URLSessionTask` to reprioritise; its own two-FIFO gate does the pacing.
        func restorePriorityOnAppear() {
            #if !os(Android)
            guard loading else { return }
            isPriorityReduced = false
            downloadTask?.resetPriority()
            #endif
        }
        
        /// Reduce the download task priority if it is in progress. See
        /// ``restorePriorityOnAppear()`` for why this does nothing on Android.
        func reducePriorityOnDisappear() {
            #if !os(Android)
            guard loading else { return }
            isPriorityReduced = true
            downloadTask?.setPriority(URLSessionTask.lowPriority)
            #endif
        }
    }
}

# Loading and Caching Audio

Decode a file, follow its progress and reuse the result.

## Overview

`WaveformLoader` is an `@Observable` class that runs the decode and exposes one `state`
property for your UI:

```swift
public enum WaveformState {
    case idle
    case loading(progress: Double)   // 0.0 ... 1.0
    case loaded(WaveformSummary)
    case failed(Error)
}
```

`WaveformView(loader:)` and `.waveformStateOverlay(_:)` handle every state for you. To build your
own UI instead, switch on it:

```swift
switch loader.state {
case .idle:                Text("No file selected")
case .loading(let p):      ProgressView(value: p)
case .loaded(let summary): WaveformView(summary: summary, currentTime: 0)
case .failed(let error):   Label(error.localizedDescription, systemImage: "xmark.circle")
}
```

**Controlling a load**

```swift
loader.load(url: fileURL, targetBars: 200, useCache: true)  // cancels any load in progress
loader.cancel()                                             // state → .idle
loader.retry()                                              // after a failure
```

**Summaries you already have** — say, fetched from your server or saved last session — skip
decoding entirely:

```swift
loader.set(savedSummary)

// Or mix decoded and precomputed items through one call:
let source: AudioSource = item.cachedSummary.map(AudioSource.precomputed) ?? .file(item.localURL)
loader.load(source: source)
```

`WaveformSummary` is `Codable`, so it is easy to store or send. For a one-off decode without a
loader: `let summary = try await WaveformLoader.load(url: url, targetBars: 200)`.

## Disk cache

`WaveformLoader` caches every decode in `~/Library/Caches/WaveformKit/`, keyed by the file's name,
size and modification date plus the decode settings. Change the file and it decodes again.

```swift
WaveformCache.remove(url: url, targetBars: 200)   // forget one file
WaveformCache.clear()                             // forget everything

WaveformCache.configuration = WaveformCache.Configuration(maximumBytes: 4 * 1024 * 1024)
let bytes = WaveformCache.currentByteSize        // for a "Clear cache (12.4 MB)" row
```

The default budget is 32 MB — about 700 files. The least recently used entries go first, and a
file you open often outlives a one-off import. `.unbounded` turns eviction off.

## See Also

- <doc:GettingStarted>
- ``WaveformLoader``
- ``WaveformCache``

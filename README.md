# imagera-swift

A Swift client for the [Imagera API](https://platform.imagera.ai). One key runs more than 400 models that make pictures, video, voice, music and 3D files, such as Seedream, HappyWan, Kling and ElevenLabs.

It runs on macOS 12, iOS 15, tvOS 15, watchOS 8, visionOS 1 and Linux, and has no dependencies. We are the team that makes Imagera.

## Install

```swift
.package(url: "https://github.com/alexadams6ix/imagera-swift.git", from: "0.1.1")
```

Add the product `Imagera` to your target.

## Make a picture

```swift
import Imagera

let imagera = ImageraClient(apiKey: key)

let result = try await imagera.run("seedream-5-5", input: [
    "prompt": "A paper boat on a calm lake at sunrise",
    "aspect_ratio": "3:2",
    "size": "2K",
])
print(result.allFiles[0].url)
```

`run` waits until the files are there. Create a key at [platform.imagera.ai/keys](https://platform.imagera.ai/keys). A test key answers with a sample file and charges nothing.

## See the price first

```swift
let price = try await imagera.estimate("happywan", input: ["prompt": "A paper boat drifts past", "duration": 5])
print(price.usd, price.heldUsd ?? price.usd)
```

The second number is the most the run can cost: when a provider fails, a backup server can finish it at a higher price.

Send the same input as for the run. Nothing runs and nothing is charged.

## Find a model and its fields

```swift
let videoModels = try await imagera.models(outputType: "video")
let schema = try await imagera.model("happywan").inputSchema
```

Every model has its own fields. The schema lists them with their allowed values. A field the model does not know is refused.

## Use your own photo

```swift
let photo = try await imagera.upload(data, contentType: "image/jpeg")
let clip = try await imagera.run("happywan-image-to-video", input: [
    "image_urls": [.string(photo.absoluteString)],
    "prompt": "The camera moves slowly closer",
])
```

A photo that is already on the web needs no upload: pass its link.

## Long runs

A video can take minutes. Start it, keep the id and ask later:

```swift
let started = try await imagera.submit("happywan", input: ["prompt": "A paper boat drifts past"])
let now = try await imagera.status(started.requestId)
if now.status == .completed {
    let files = try await imagera.result(started.requestId).allFiles
}
```

If a call ends without an answer, send it again with the same `idempotencyKey`. You get the run that already started, not a second one. `run` repeats by itself for a few seconds. To call `run` again after that, give it an `idempotencyKey` of your own the first time.

## Inside an app

A key inside an app that you give to others can be read out of it. Put the key on a server of yours, let the server pass calls on to `https://api.imagera.ai`, and point the client at it:

```swift
let imagera = ImageraClient(proxy: URL(string: "https://example.com/imagera")!, headers: ["Authorization": "Bearer \(session)"])
```

## Errors

- `ImageraError.api`: the API refused the request. The `code` is one of [this list](https://api.imagera.ai/docs/errors.md).
- `ImageraError.notCompleted`: the run failed or was cancelled. A failed run costs nothing.
- `ImageraError.timedOut`: `run` stopped waiting. The run goes on, and the error has its id.

## Links

[API documentation](https://platform.imagera.ai/docs) · [Models and prices](https://platform.imagera.ai/models) · [Imagera](https://imagera.ai)

MIT licence.

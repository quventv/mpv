<div align="center">

<img src="header.svg" alt="mpv, Quven fork" width="100%">

<br>

[![Licence](https://img.shields.io/badge/licence-LGPL--2.1%2B-ff7a33?style=flat-square)](https://github.com/quventv/mpv/blob/quven/android-vk-interop/LICENSE.LGPL)
[![Upstream](https://img.shields.io/badge/upstream-mpv--player%2Fmpv-691f69?style=flat-square&logo=mpv&logoColor=white)](https://github.com/mpv-player/mpv)
![Upstream merged](https://img.shields.io/badge/upstream%20merged-2026--10--16-444?style=flat-square)
![Android](https://img.shields.io/badge/Android-Vulkan-3DDC84?style=flat-square&logo=android&logoColor=white)
![Apple](https://img.shields.io/badge/iOS%20%C2%B7%20tvOS-Metal-000?style=flat-square&logo=apple&logoColor=white)
![Last commit](https://img.shields.io/github/last-commit/quventv/mpv/quven%2Fandroid-vk-interop?style=flat-square)

[Branches](#branches) &nbsp;·&nbsp; [Android](#android) &nbsp;·&nbsp; [Apple](#apple) &nbsp;·&nbsp; [Building](#building) &nbsp;·&nbsp; [Quven builds](#quven-builds) &nbsp;·&nbsp; [Licence](#licence)

</div>

---

[Quven](https://quven.tv) is a self-hosted media server. Its players on Android phones and tablets, iPhone, iPad and
Apple TV are built on libmpv, from this fork of [mpv](https://github.com/mpv-player/mpv).

The fork follows upstream and adds what those players need:

| Addition | Platform | Summary |
|---|---|---|
| [`aimagereader-vk`](#hardware-decoding-under-vulkan) | Android | MediaCodec frames reach the Vulkan renderer without a copy through system memory |
| [Dolby Vision metadata](#dolby-vision-metadata) | Android | An FFmpeg patch that keeps the RPU on hardware-decoded frames |
| [OpenGL ES synchronisation](#opengl-es-synchronisation) | Android | Fence waits and later buffer release in the existing GL interop |
| [`gpu-context=metal`](#metal-context) | Apple | A context that renders into a `CAMetalLayer` through libplacebo's Metal backend |
| [Frame mirroring](#frame-mirroring) | Apple | Every presented frame handed back to the host as an `IOSurface` |

Everything else behaves as the [mpv manual](https://mpv.io/manual/master/) describes.

## Branches

| Branch | Used for | Pinned revision |
|---|---|---|
| [`quven/android-vk-interop`](https://github.com/quventv/mpv/tree/quven/android-vk-interop) | Android phones and tablets | `b21e51b89447c4407355d0d1a70997b21124feca` |
| [`quven/metal-context`](https://github.com/quventv/mpv/tree/quven/metal-context) | iOS, iPadOS and tvOS | `fa3111df418c5e9970705de2412604ce31e7d60e` |
| [`master`](https://github.com/quventv/mpv/tree/master) | Upstream mpv, without changes | |

> [!NOTE]
> The Metal branch also contains an earlier version of the Android Vulkan interop. Android builds should use the Android
> branch, which holds the later fixes.

## Android

### Hardware decoding under Vulkan

With `gpu-context=androidvk`, upstream mpv uses the Android hardware decoder through `mediacodec-copy`, which brings
every frame back to system memory. The new driver,
[`hwdec_aimagereader_vk.c`](https://github.com/quventv/mpv/blob/quven/android-vk-interop/video/out/hwdec/hwdec_aimagereader_vk.c),
makes plain `hwdec=mediacodec` work under Vulkan:

```sh
--vo=gpu-next --gpu-context=androidvk --hwdec=mediacodec
```

```mermaid
flowchart LR
    A[MediaCodec] --> B[AImageReader]
    B --> C[AHardwareBuffer<br/>imported as VkImage]
    C -->|external format| D[Compute pass<br/>RGBA16 texture]
    C -->|NV12 or P010| E[Planes wrapped<br/>directly]
    D --> F[libplacebo]
    E --> F
```

| Path | When it applies | State |
|---|---|---|
| Compute pass | The driver exposes decoder buffers as an opaque external format | In use. Recorded on a Samsung Galaxy S24 FE (Xclipse 940) |
| Direct planes | The driver reports a standard two-plane format | Written, not yet exercised on hardware |

The compute pass samples the buffer through a `VkSamplerYcbcrConversion` built from the model, range and chroma position
that the driver suggests. Synchronisation uses a timeline semaphore shared with libplacebo, and the resources of a frame
are released only after the GPU has finished with them. The decoder's acquire fence is imported as a semaphore where
`VK_KHR_external_semaphore_fd` is available; otherwise the processor waits on it for at most 100 ms.

Requirements: Android 8 (API 26), `VK_ANDROID_external_memory_android_hardware_buffer`, YCbCr sampler conversion and
timeline semaphores. Vulkan entry points newer than 1.0 are resolved at run time, so the library still loads on older
Android releases.

Quven selects this path on 64-bit devices with Vulkan 1.3. Where its player uses libmpv on other devices, it renders
with `gpu-context=android` and `mediacodec-copy`.

### Dolby Vision metadata

FFmpeg's MediaCodec decoder does not attach the Dolby Vision RPU to its frames.
[`quven-ffmpeg-dovi-mediacodec.patch`](https://github.com/quventv/mpv/blob/quven/android-vk-interop/quven-build/quven-ffmpeg-dovi-mediacodec.patch)
reads it from each HEVC packet and attaches it to the matching output frame. It applies to FFmpeg n8.1.2.

On the compute path the picture is already RGB when libplacebo receives it, so Dolby Vision reshaping is switched off.
The brightness metadata of each scene still drives tone mapping.

### OpenGL ES synchronisation

The upstream GL interop, `hwdec_aimagereader`, is changed on this branch:

* the GPU waits on the decoder's fence before sampling a frame, where the driver supports it;
* a buffer returns to MediaCodec once the draw that sampled it has completed, or after 100 ms;
* the external texture stays bound between frames;
* the image reader holds five images instead of three.

Quven's own player does not take this path, since it uses `mediacodec-copy` on OpenGL ES.

### Embedding

| Change | Why a host needs it |
|---|---|
| `mpv_lavc_set_java_vm(vm)` in `client.h` | FFmpeg is linked inside libmpv, so the host cannot call `av_jni_set_java_vm` itself. Without it MediaCodec stays unavailable |
| `AAUDIO_FORMAT_IEC61937` fallback | The AAudio output compiles against NDK headers older than API 34 |

## Apple

### Metal context

[`video/out/metal`](https://github.com/quventv/mpv/tree/quven/metal-context/video/out/metal) adds a context that draws
into a `CAMetalLayer` owned by the host, using the
[Metal backend of our libplacebo fork](https://github.com/quventv/libplacebo).

```c
int64_t wid = (int64_t)(intptr_t)(__bridge void *)metalLayer;
mpv_set_option(mpv, "wid", MPV_FORMAT_INT64, &wid);

mpv_set_option_string(mpv, "vo", "gpu-next");
mpv_set_option_string(mpv, "gpu-api", "metal");
mpv_set_option_string(mpv, "gpu-context", "metal");
mpv_set_option_string(mpv, "hwdec", "videotoolbox");
```

The context reads the layer's `drawableSize` and reconfigures when it changes, which covers resizes that UIKit performs
on its own, such as a rotation. The VideoToolbox interop accepts a Metal device, so decoded frames are used as textures
without a copy.

### Frame mirroring

Each presented frame can also be delivered to the host, cropped to the video rectangle. Quven uses this to feed Picture
in Picture and AirPlay.

| Option | Value |
|---|---|
| `metal-frame-mirror-cb` | A `pl_mtl_frame_cb` function pointer, passed as `int64` like `wid` |
| `metal-frame-mirror-priv` | The pointer handed back to that function |

The calling contract is documented in
[`metal.h`](https://github.com/quventv/libplacebo/blob/quven/metal-backend/src/include/libplacebo/metal.h).

## Building

The fork builds with Meson, as mpv does. Add the options for the target platform to your cross build:

| Platform | Meson options | Dependency |
|---|---|---|
| Android | `-Dlibmpv=true -Dvulkan=enabled -Dandroid-media-ndk=enabled` | Vulkan headers 1.4.309 or later; libplacebo built with Vulkan and `vk-proc-addr` |
| Apple | `-Dlibmpv=true -Dmetal=enabled -Dvideotoolbox-pl=enabled` | [quventv/libplacebo](https://github.com/quventv/libplacebo) built with `-Dmetal=enabled` |

## Quven builds

Both are LGPL builds (`-Dgpl=false`, FFmpeg without GPL or non-free components) on FFmpeg n8.1.2, linked into a single
dynamic library. FFmpeg is configured with `--enable-version3`, so each binary as a whole falls under version 3 of the
LGPL.

| | Android | Apple |
|---|---|---|
| Artefact | `libmpv.so` for arm64-v8a and armeabi-v7a | `libmpv.xcframework` for iOS and tvOS 13 or later |
| Build harness | [libmpv-android-video-build](https://github.com/media-kit/libmpv-android-video-build) at `1ecf5100` | [karelrooted/libmpv](https://github.com/karelrooted/libmpv) at `3e370bb6` |
| libplacebo | v7.360.1 | [quventv/libplacebo](https://github.com/quventv/libplacebo) at `fde68d10` |
| Further libraries | shaderc 2026.2, libdovi 3.3.2 | shaderc 2026.2, libdovi 3.3.2, SPIRV-Cross 1.4.350.1, libass 0.17.5, HarfBuzz 14.2.1, MoltenVK 1.4.1 |

The scripts that produce these artefacts, with their patches, are published in `quven-build` on each branch:

| Platform | Script | Patches |
|---|---|---|
| Android | [`build-libmpv-android.sh`](https://github.com/quventv/mpv/blob/quven/android-vk-interop/quven-build/build-libmpv-android.sh) | `media-kit-lgpl-mpv041.patch`, `quven-ffmpeg-dovi-mediacodec.patch` |
| Apple | [`build-libmpv-apple.sh`](https://github.com/quventv/mpv/blob/quven/metal-context/quven-build/build-libmpv-apple.sh) | `karelrooted-lgpl-mpv041-apple.patch` |

```sh
# Android, from a macOS or Linux host
git clone --branch quven/android-vk-interop https://github.com/quventv/mpv.git
mpv/quven-build/build-libmpv-android.sh --abi arm64

# Apple, from macOS with Xcode
git clone --branch quven/metal-context https://github.com/quventv/mpv.git
mpv/quven-build/build-libmpv-apple.sh --platform ios
```

Each script fetches its pinned sources and writes the library under `quven-build`. The Apple script also edits some
sources as it compiles: it adds a MoltenVK context as a fallback, removes the EDR calls from the tvOS build and adjusts
the iOS OpenGL ES path.

## Licence

mpv is licensed under the GPL, version 2 or later, and under the LGPL, version 2.1 or later, when built without its GPL
parts, as Quven builds it. Quven's changes are offered under the same terms. See `Copyright`, `LICENSE.GPL` and
`LICENSE.LGPL`.

Problems that also occur with upstream mpv belong in the [upstream tracker](https://github.com/mpv-player/mpv/issues).

---

<div align="center">
<sub>Maintained by <a href="https://quven.tv">Quven Technologies S.R.L.</a> &nbsp;·&nbsp; info@quven.tv</sub>
</div>

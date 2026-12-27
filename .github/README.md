<img src="header.svg" alt="mpv, Quven fork" width="100%">

[![Licence](https://img.shields.io/badge/licence-LGPL--2.1%2B-ff7a33?style=flat-square)](https://github.com/quventv/mpv/blob/quven/android-vk-interop/LICENSE.LGPL)
[![Upstream](https://img.shields.io/badge/upstream-mpv--player%2Fmpv-691f69?style=flat-square&logo=mpv&logoColor=white)](https://github.com/mpv-player/mpv)
![Upstream merged](https://img.shields.io/badge/upstream%20merged-2026--12--06-444?style=flat-square)
![Android](https://img.shields.io/badge/Android-Vulkan-3DDC84?style=flat-square&logo=android&logoColor=white)
![Apple](https://img.shields.io/badge/Apple-Metal-000?style=flat-square&logo=apple&logoColor=white)
![Last commit](https://img.shields.io/github/last-commit/quventv/mpv/quven%2Fandroid-vk-interop?style=flat-square)

This is the libmpv inside the [Quven](https://quven.tv) players for Android phones and tablets, iPhone, iPad and Apple
TV. It is [mpv](https://github.com/mpv-player/mpv) with the changes below; for everything else, see the
[mpv manual](https://mpv.io/manual/master/).

| Branch | Platform | Revision Quven builds |
|---|---|---|
| [`quven/android-vk-interop`](https://github.com/quventv/mpv/tree/quven/android-vk-interop) | Android | `3f757cccbec8bf3374d5872c930ccf5a49305a94` |
| [`quven/metal-context`](https://github.com/quventv/mpv/tree/quven/metal-context) | iOS, iPadOS, tvOS | `68f6a9c52a56cecd4c6ea61e12db3605344d35fa` |
| [`master`](https://github.com/quventv/mpv/tree/master) | Upstream mpv, unchanged | |

The Metal branch also carries an older copy of the Android interop, so build Android from the Android branch.

## Android

### Zero-copy decoding under Vulkan

Upstream mpv has to fall back to `mediacodec-copy` with `gpu-context=androidvk`, which copies every frame through system
memory. The new `aimagereader-vk` driver
([source](https://github.com/quventv/mpv/blob/quven/android-vk-interop/video/out/hwdec/hwdec_aimagereader_vk.c))
keeps frames on the GPU:

```sh
--vo=gpu-next --gpu-context=androidvk --hwdec=mediacodec
```

MediaCodec renders into an `AImageReader`, and each `AHardwareBuffer` is imported as a `VkImage`.

| Buffer format from the driver | Handling | State |
|---|---|---|
| Opaque external format | One compute pass into an RGBA16 texture, through the driver's `VkSamplerYcbcrConversion` | In use. A Galaxy S24 FE (Xclipse 940) reports this kind |
| NV12 or P010 | Planes wrapped directly as libplacebo textures | Never run on hardware |

* Needs Android 8 (API 26), `VK_ANDROID_external_memory_android_hardware_buffer`, YCbCr conversion and timeline semaphores.
* A timeline semaphore orders the work with libplacebo; a frame is freed once the GPU is done with it.
* The decoder fence becomes a semaphore with `VK_KHR_external_semaphore_fd`, otherwise a CPU wait of up to 100 ms.
* Vulkan calls newer than 1.0 are looked up at run time, so the library still loads on older Android.
* Quven uses this path on 64-bit devices with Vulkan 1.3, and `mediacodec-copy` over OpenGL ES elsewhere.

### Dolby Vision

FFmpeg's MediaCodec decoder drops the RPU.
[This patch](https://github.com/quventv/mpv/blob/quven/android-vk-interop/quven-build/quven-ffmpeg-dovi-mediacodec.patch)
(FFmpeg n9.1) reads it from the HEVC stream and puts it back on each frame. On the compute path the picture is already
RGB, so reshaping is off; scene brightness still drives tone mapping.

### OpenGL ES

The existing `hwdec_aimagereader` now:

* waits on the decoder fence before sampling, where the driver allows;
* returns a buffer only after its draw has finished, or after 100 ms;
* keeps the external texture bound between frames;
* holds five images instead of three.

Quven does not use this path itself.

### For embedders

Call `mpv_lavc_set_java_vm(vm)` before any decoder opens. FFmpeg is linked inside libmpv, so a host cannot reach
`av_jni_set_java_vm`, and MediaCodec stays off without it. The AAudio output also builds with headers older than API 34.

## Apple

A [Metal context](https://github.com/quventv/mpv/tree/quven/metal-context/video/out/metal) draws into your
`CAMetalLayer` through [our libplacebo backend](https://github.com/quventv/libplacebo).

```c
int64_t wid = (int64_t)(intptr_t)(__bridge void *)metalLayer;
mpv_set_option(mpv, "wid", MPV_FORMAT_INT64, &wid);
mpv_set_option_string(mpv, "vo", "gpu-next");
mpv_set_option_string(mpv, "gpu-api", "metal");
mpv_set_option_string(mpv, "gpu-context", "metal");
mpv_set_option_string(mpv, "hwdec", "videotoolbox");
```

One audio session serves every player in the app and closes when the last one does.

VideoToolbox frames are used as textures without a copy. When the layer's `drawableSize` changes, on rotation for
instance, the context reconfigures by itself.

Two options hand each presented frame back to the app, cropped to the video, which Quven uses for Picture in Picture and
AirPlay. Both take a pointer as `int64`:

| Option | Value |
|---|---|
| `metal-frame-mirror-cb` | A `pl_mtl_frame_cb`, described in [`metal.h`](https://github.com/quventv/libplacebo/blob/quven/metal-backend/src/include/libplacebo/metal.h) |
| `metal-frame-mirror-priv` | The pointer passed back to it |

## Build

| Platform | Meson options | Also needed |
|---|---|---|
| Android | `-Dlibmpv=true -Dvulkan=enabled -Dandroid-media-ndk=enabled` | Vulkan headers 1.4.309, libplacebo with `vk-proc-addr` |
| Apple | `-Dlibmpv=true -Dmetal=enabled -Dvideotoolbox-pl=enabled` | [quventv/libplacebo](https://github.com/quventv/libplacebo) with `-Dmetal=enabled` |

To rebuild what Quven ships, use the scripts in `quven-build`. They fetch their pinned sources and write the library
next to themselves.

```sh
# Android, on macOS or Linux
git clone --branch quven/android-vk-interop https://github.com/quventv/mpv.git
mpv/quven-build/build-libmpv-android.sh --abi arm64

# Apple, on macOS with Xcode
git clone --branch quven/metal-context https://github.com/quventv/mpv.git
mpv/quven-build/build-libmpv-apple.sh --platform ios
```

| | Android | Apple |
|---|---|---|
| Output | `libmpv.so`, arm64-v8a and armeabi-v7a | `libmpv.xcframework`, iOS and tvOS 15+ |
| Based on | [libmpv-android-video-build](https://github.com/media-kit/libmpv-android-video-build) `1ecf5100` | [karelrooted/libmpv](https://github.com/karelrooted/libmpv) `3e370bb6` |
| libplacebo | v7.387.0 | [quventv/libplacebo](https://github.com/quventv/libplacebo) `fc7de370` |
| Also linked | shaderc 2026.5, libdovi 3.4.0, libass 0.17.5, HarfBuzz 15.2.0, FreeType 2.15.0, FriBidi 1.0.18, dav1d 1.5.5, FontConfig 2.18.4, Expat 2.11.0, libxml2 2.15.4, libiconv 1.19, Mbed TLS 3.6.8 | shaderc 2026.5, libdovi 3.4.0, SPIRV-Cross 1.4.363.0, libass 0.17.5, HarfBuzz 15.2.0, FreeType 2.15.0, FriBidi 1.0.18, dav1d 1.5.5, Little CMS 2.20, uchardet 0.0.8, MoltenVK 1.4.2 |

Both use FFmpeg n9.1 and produce one dynamic library. While compiling, the Apple script also patches sources: it adds
a MoltenVK fallback context, drops the EDR calls on tvOS and fixes the iOS OpenGL ES path.

## Licence

mpv is GPL 2+, or LGPL 2.1+ when built without its GPL parts, as here, and our changes carry the same terms. FFmpeg is
configured with `--enable-version3`, which makes the shipped binaries LGPL 3.

Report problems that also happen in upstream mpv to [its tracker](https://github.com/mpv-player/mpv/issues). The fork is
maintained by [Quven Technologies S.R.L.](https://quven.tv), info@quven.tv.

# Third-party notices

## Mirai transport

The transport library in `src/transport` adapts Mirai's `net/` package. Its README lists what came from
there.

Copyright (c) 2026 The Mirai Authors

The [MIT license](LICENSE) in this distribution also applies to that code.

## FFmpeg (Windows release)

The Windows release contains unmodified FFmpeg libraries under the GNU LGPL version 3, whose text is in
`licenses/FFmpeg-LICENSE.txt`. You may replace the DLLs in `app` with your own build. The build and its
sources are at https://github.com/FFmpeg-Builds/FFmpeg-Builds (`src/ffmpeg-sdk.ps1` names the exact one).

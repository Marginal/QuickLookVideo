Building
========

Prerequisites
-------

* Requires Xcode with macOS 15 SDK or later.
* Before building, update submodules with `git submodule update --init --recursive`.
* ffmpeg and its dependencies require "Meson", "Ninja", "pkg-config" and the "NASM" assembler to build. You can obtain them
  through [Homebrew](https://brew.sh) via `brew install meson ninja pkg-config nasm`. The built executables and libraries
  won't depend on Homebrew.

Products
-------

The Xcode project `QLVideo.xcodeproj` builds the following Products:

* QuickLook Video.app - App that hosts plugins and extensions, and registers the
  [Uniform Type Identifiers](http://developer.apple.com/library/mac/documentation/General/Conceptual/DevPedia-CocoaCore/UniformTypeIdentifier.html)
  of the media types that the plugins understand.
* mdimporter - Spotlight plugin that provides metadata.
* formatreader - Media extension that demuxes non-native file types and decodes audio.
* videodecoder - Media extension that decodes non-native video.
* contactsheet - Service that provides previews of video files as a series of snapshots.
* simpleplayer - Helper app for debugging the mdimporter plugin and the formatreader and videodecoder extensions.
  Plays files using AVFoundation. Not included in the main app.
* ffmpeg - The [FFmpeg](http://ffmpeg.org/) libraries. The app and its extensions depend on these.
  Also builds a standalone version of the `ffprobe` executable for bug reporting.
* dav1d - Support for the [AV1](https://en.wikipedia.org/wiki/AV1) codec. ffmpeg depends on this.
* zimg - Support for format and HDR colour conversion. ffmpeg depends on this.

Debugging
---------

All executables produce output in the system log. Use the filter `subsystem:uk.org.marginal.qlvideo` in the
Console app, or `sudo log stream --style compact --debug --predicate 's=uk.org.marginal.qlvideo'` in
the Terminal.

In addition, you can dump a summary of the extensions' internal state to the system log with
`killall -info "QLVideo Formats"` or `killall -info "QLVideo Codecs"`. 

To debug in Xcode, first build the "Quicklook Video" target once. Then switch targets depending on what you wish to debug:

* mdimporter\
  You can test the import with `mdimport -t -d2 /path/to/testfile`. (Note that this
  shows what the importer returns which is not the same as what Spotlight stores - see
  [here](https://stackoverflow.com/questions/16354044/custom-spotlight-importer-and-finders-get-info-more-info-section/27283368#27283368)
  for a writeup of the latter).\
  The mdimporter executable is not debuggable but you can debug its primary `GetMetadataForFile()` function. Edit the "Run" scheme:
  - Executable: simpleplayer.app
  - Debug executable: ✔\
  Choose a testfile in the simpleplayer application.
* formatreader\
  Edit the "Run" scheme for the "formatreader" target as follows:
  - Executable: simpleplayer.app
  - Debug executable: ✔\
  Choose a testfile in the simpleplayer application.
* videodecoder\
  Edit the "Run" scheme for the "videodecoder" target as follows:
  - Executable: simpleplayer.app
  - Debug executable: ✔\
  Choose a testfile in the simpleplayer application.
* contactsheet\
  Edit the "Run" scheme:
  - Executable: navigate to "QLVideo Contact Sheet.app" in "$BUILT_PRODUCTS_DIR/QuickLook Video.app/Contents/Helpers/"
  - Debug executable: ✔\
  Select a video file in Finder and choose "View Contact Sheet" from Finder's Services menu.

Code paths
----------

The relationship between formatreader, videodecoder and the macOS demuxers and codecs is
complicated. There are a number of paths through the code depending on the file type and codec:

* formatreader + macOS codec:\
  Non-native file types e.g. .mkv, .wmv etc are demuxed via FFmpeg. For codecs that are natively
  supported by macOS e.g. H264, HEVC, HEVC+DV, AV1 (where supported by hardware), etc, formatreader
  returns a format description that causes AVFoundation to pass the demuxed packets to a macOS codec.
* formatreader + videodecoder:\
  Non-native file types e.g. .mkv, .wmv etc are demuxed via FFmpeg. For codecs that are not natively
  supported by macOS e.g. VP9, AV1 (where not supported by hardware), DivX, WMV, RV, etc,
  formatreader returns a format description that causes AVFoundation to pass the demuxed packets to
  videodecoder, and that also contains relevant FFmpeg state. videodecoder has a number of possible
  paths to decode the content:
  - VP9: Passed to macOS VideoToolbox acceleration for decode and display.
  - SDR content e.g. DivX, MPEG-4, WMV: Decoded via FFmpeg. Converted to 24bit RGB for display using
    macOS vImage acceleration.
  - HDR content: Decoded via FFmpeg. Converted to a suitable 10bit YUV format for display by
    optimised AVX2 or neon code.
* macOS demuxer + videodecoder:\
  Native file types e.g. .mov, .mp4 are demuxed by a macOS demuxer. For codecs that are not natively
  supported by macOS but that are registered by videodecoder e.g. 'avc3' H264, 'hev1' HEVC, QT, DXV,
  HAP, NotchLC, AVFoundation passes the demuxed packets to videodecoder. In addition to the paths
  above:
  - 'avc3' H264, 'hev1' HEVC: Converted to 'avc1' H264 or 'hvc1' HEVC and passed to macOS
    VideoToolbox acceleration for decode and display.
  - RGB and palletised content e.g. QT, DXV, HAP: Decoded via FFmpeg. Converted to 24/32bit RGB for
    display by FFmpeg's sws_scale library.
  - Fallback for anything not handled above: e.g. DXV HQ: Decoded via FFmpeg. Converted to 24/32bit
    RGB for display by FFmpeg's zscale filter plus vImage acceleration.

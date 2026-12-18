# Separate X and Y resolutions

On SANE scanners with separate resolution controls, Scan also shows native X and Y menus.
For an Epson V600 with the epkowa driver, these can reach 6400 and 9600 dpi respectively.
Only resolutions the driver accepts without rounding or dropping the bit depth are listed.
The ordinary resolution menu still requests the same resolution in both directions.

When X and Y differ, the roll keeps two files in `scans/`: the untouched native pixel grid
in a `.native.tiff`, with separate TIFF resolution tags, and a square-pixel working scan.
The working scan interpolates only the lower-density axis to the higher density. It does
not add optical detail, but keeps the native detail from both axes while maintaining the
correct proportions in frame detection, Develop and exports. The frame's JSON records
`native_scan` and `capture_dpi`. A square-pixel capture keeps the existing single-file layout.

The command line can save a native TIFF directly:

```sh
minilab scan frame.tiff --dpi 6400 --dpi-y 9600
```

Different X and Y resolutions require a TIFF destination because PPM cannot record their
pixel aspect ratio. A setting accepted by a driver still needs a scan on that hardware to
confirm the resulting image. Scanner options alone do not start a scan.

The size estimate includes both uncompressed 16-bit TIFFs for rectangular scans.
Actual disk use depends on TIFF compression. When changing source or reopening
a scanner, a native pair is kept only if the new source offers both values.
Normal scans and previews explicitly reset active X/Y controls to the common dpi.
If saving the native archive fails, the app reports that failure and keeps the
working frame with its crop and turns.

When an infrared pass is available, its native grid is also archived as a
`.native.ir.tif`. The working plane is resampled to the working RGB image
before the roll aligns it. The estimate includes both infrared files as well.

Native TIFFs are spooled to temporary files in the roll's scans folder on the scan thread.
Each encoded native buffer is freed before the working image is made. The original RGB pixels
are released after resampling, and the working RGB allocation is released after encoding its PPM.
The queued result carries the native paths, not native TIFF byte arrays. The roll moves those
files to `01.native.tiff` and `01.native.ir.tif` before storing the working scan. A dropped queued
result removes its temporary files. Archive failures still report an error while retaining the
working frame's crop and turns.

The common resolution can have values that the individual axis menus do not list, as in epkowa.
For an ordinary scan, minilab sets the common control, reads the active axes back and only sets
an axis that differs. Synthetic tests cover that coupled behaviour and independent axes using
`src/scan/sane_fake.zig`.

A V600 device test on 2026-12-01 captured a small film area at 6400 x 9600 dpi, then at ordinary
1600 dpi in the same open epkowa session, with infrared off. TIFF metadata confirmed a native
17272 x 1920 image at 6400 x 9600 dpi, a 25908 x 1920 working image at 9600 square, and a
4312 x 320 follow-up at 1600 square. The follow-up kept no native archive or stale capture dpi.

The tested backend advertises common resolutions of 400, 800, 1600 and 3200 dpi. A separate
options-only SANE probe rounded a 2400 dpi request to 1600. The device reset test therefore used
1600 dpi; the common 2400 dpi case remains covered by the synthetic coupled-control test.
Verbose logs, TIFF metadata and matching native/working crops accompany
[PR #73](https://github.com/vdmkenny/minilab/pull/73).

Process high-water memory was about 1.14 GiB for the roughly 68.55 x 5.08 mm acquisition,
including the holder across the film. This does not establish full-frame peak memory.

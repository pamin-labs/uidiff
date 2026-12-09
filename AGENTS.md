# Repository Instructions

uidiff aligns screenshot content that only moved and boxes real changes. It emits numbered regions as JSON. It is MIT-licensed and open source; contributions follow [CONTRIBUTING.md](CONTRIBUTING.md).

Follow the public pamin-labs/skills engineering rules in [core](.agents/skills/pamin-engineering/references/core.md), [Zig](.agents/skills/pamin-engineering/references/zig.md), and [performance](.agents/skills/pamin-engineering/references/performance.md).

## Rules

- Prioritize performance, then memory, CPU, and disk use. Size buffers once from the image, keep allocations out of pixel and row loops, and use SIMD on the pixel kernel. Report before and after measurements of the CLI, by the method in `bench/README.md`, for performance claims; `zig build bench` shows the stages.
- Keep runtime safety enabled throughout uidiff. `tests/source/safety.zig` enforces this in `src/`. The build accepts Debug and ReleaseSafe for Zig code.
- Write uidiff code in Zig. A C file is reserved for a C library implementation unit or an ABI operation that Zig cannot supply. Each such file documents why it exists.
- Use the Zig version and dependency hashes pinned in `build.zig.zon`. Upgrade the toolchain separately.
- The tests in `tests/` and beside the code are the specification. A behaviour change updates them in the same change.
- Logs and errors name files and counts only.
- Write changes in English and use scoped Conventional Commits.
- A release archive ships `LICENSE` and `THIRD_PARTY_NOTICES` beside the binary. The notices cover the PNG, JPEG and WebP decoder dependencies and the embedded IBM Plex Sans bitmap glyphs.
- **Exception to core's "Commits and PRs" section:** this repository takes contributions through the open-source flow in [CONTRIBUTING.md](CONTRIBUTING.md); where core's section asks for more, CONTRIBUTING.md wins.
- **Exception to core's text and locales rule:** the CLI's usage text and error lines are English only, as developer tools' usually are. Machine output is one JSON line per comparison, carrying the versioned JSON report, or a stable error name in a failed line's `error` field: the library's error set (`ImageTooLarge`, `SheetIsInput`) or a request line's (`InvalidInput`, `InvalidScale`, `LineTooLong`). The command line refuses a bad `--scale` value as a usage error, never as `InvalidScale`. Callers that show text to end users localize from those.

## Layout

Zig source files use snake_case identifiers as basenames. `tests/source/order.zig` checks that a direct Zig file import binds to its basename without `.zig`. Named build modules and declarations selected from an import keep their own names.

- `build.zig` names the build steps and wires the products and checks. `build/codecs.zig` compiles, patches and translates the vendored C libraries.
- `src/root.zig` exposes the public library. It imports only module roots, the files beside each layer directory, the `library_options` build module, and in a test declaration the test-only file the Layers table lists for it. Its `command` namespace shows the file pipeline's load and compare steps to the CLI only: the published `uidiff` module builds it empty.
- `src/testing.zig` is the private `uidiff_testing` module created for repository test runners. It exposes procedural RGBA canvases and painters, assertions over public comparison results, and bounded RGBA inputs for fuzzing. Beside it, `src/testing/jpeg.zig` builds procedural JPEG streams (a one-pixel grayscale image, frame headers and progressive scans) for the JPEG decoder's grayscale, header, warning, scan-limit and mismatch tests, the codec facade's probe tests and the file pipeline's preflight and overlapped-decode tests, and `src/testing/required.zig` fails a filtered gate runner that selects no test.
- `src/value.zig` and `src/value/` hold shared values and the image and memory bounds. Value modules depend only on other values and the standard library. `src/value/geometry.zig` holds sizes, sides, rectangles, column and row ranges, axes and which end of an extent along one, and the bounds on an image's dimensions; `src/value/findings.zig` holds what a comparison found and the checks a caller-built finding passes; `src/value/rounding.zig` holds integer division rounded to the nearest integer. Packed pixel SIMD lanes, the run equality and difference kernels and the byte bounds are owned by `src/value/image.zig`.
- `src/codec.zig` and `src/codec/` handle format detection, bounded file reads, dimension and memory-budget checks, decoding and PNG encoding. `src/codec/types.zig` holds the shared decoder header type, and `src/codec/memory.zig` and `src/codec/memory.h` hold the C allocation hooks. Only `src/codec/png/stb.zig` imports the translated stb_image header, only `src/codec/jpeg.zig` the translated libjpeg-turbo bridge under `src/codec/jpeg/`, and only `src/codec/webp.zig` the translated libwebp decoder header; the encoder headers are translated separately for the fixture generator, so the shipped library never includes them. `src/codec/png.zig` exposes PNG registration, decoding and encoding through the bounded streams in `src/codec/png/`. The PNG byte vector widths live in `src/codec/png/simd.zig`. `src/codec/png/streams.zig` writes the PNG decoder tests' synthetic streams and builds the encoder's strip-test image.
- `src/diff.zig` owns the comparison API and resolves collected regions. The comparison internals in `src/diff/` are named, with their tiers, under Layers. `src/diff/detect/` holds what `src/diff/detect.zig` writes the change mask with: the rasters it samples and their backdrops (`src/diff/detect/raster.zig`), the YIQ color distance (`src/diff/detect/distance.zig`), anti-aliasing (`src/diff/detect/antialias.zig`), coverage redistributed around an edge (`src/diff/detect/coverage.zig`) and whether one pixel past the threshold is a change (`src/diff/detect/change.zig`). `src/diff/rows/recolor.zig` identifies runs of changed color within aligned bands. `src/diff/rows/row_key.zig` hashes each row run into the key alignment pairs rows by. `src/diff/span/` holds the changed span's parts behind `src/diff/span.zig`: the band walk that compares paired rows and confirms key pairings by their bytes (`src/diff/span/bands.zig`), the moves alignment supports (`src/diff/span/motion.zig`), the rows aligned to a gap (`src/diff/span/unpaired.zig`), the evidence one comparison gathers: its candidate boxes, moves and revealed content, kept or dropped together (`src/diff/span/evidence.zig`), and the workspace one comparison owns: its row keys, bands, change mask and the alignment's buffers (`src/diff/span/workspace.zig`). `src/diff/regions/` holds what `src/diff/regions.zig` collects and resolves regions with; among its parts, `src/diff/regions/collector.zig` accumulates candidate boxes and merges those within the merging distance, and `src/diff/regions/fill.zig` flood-fills a band's change mask into connected components and adds their boxes to the collector. `src/diff/regions/rules/` holds the rules `src/diff/regions/rules.zig` runs over the collected visible edits, one file per rule; the stages run in the order its stage list names them, reading the pass (`src/diff/regions/rules/pass.zig`) and the models several rules share: device-pixel indexes, whole-pixel boxes and the viewport (`src/diff/regions/rules/device.zig`), color transmission through a scrim (`src/diff/regions/rules/scrim.zig`) and text lines (`src/diff/regions/rules/text_lines.zig`). The overlay rule (`src/diff/regions/rules/overlay.zig`) runs after numbering, outside the stage list. `src/annotate.zig` and `src/annotate/` number and place labels and draw the annotated sheet. `src/annotate/sheet.zig` composes the overview and the detail rows. `src/report.zig` owns the versioned JSON report.
- `src/annotate/sheet/` plans the overview, ribbons and details for the row compositor in `src/annotate/sheet.zig`.
- `src/annotate/drawing/` owns row drawing, sheet copy, palette, bitmap text and the font atlas behind `src/annotate/drawing.zig`.
- `src/annotate/badges/` owns badge placement, routing and drawing behind `src/annotate/badges.zig`.
- `src/annotate/detail/` owns a numbered region's detail behind `src/annotate/detail.zig`: its types (`src/annotate/detail/types.zig`), close-up geometry and sampling (`src/annotate/detail/crops.zig`) and the focus windows of a panoramic sheet (`src/annotate/detail/focus.zig`).
- `src/pipeline.zig` is the file pipeline: it checks the options once, decodes both files, compares them and writes the sheet atomically. The CLI calls it and only translates. `src/pipeline/` holds its parts apart from that sequence: the paths and diagnostics both share (`src/pipeline/types.zig`), opening, preflighting and decoding the inputs (`src/pipeline/inputs.zig`), encoding and writing the sheet (`src/pipeline/sheet.zig`), keeping the sheet from replacing an input (`src/pipeline/destination.zig`), and the allocator the decode worker shares (`src/pipeline/shared_allocator.zig`).
- `src/cli.zig` is the CLI entry and `src/cli/` its command syntax behind `src/cli/syntax.zig` (`src/cli/syntax/`: the argument syntax and usage text in `src/cli/syntax/args.zig`, the request and its JSON line syntax in `src/cli/syntax/request.zig`), the one loop that runs each request and writes its output line, loading the next request while it answers the current one (`src/cli/run.zig`), with the request on its way through it, where requests come from and the line each is answered with in `src/cli/run/`, exit statuses (`src/cli/status.zig`), the block-reusing allocator the loop compares through (`src/cli/reuse.zig`), the CLI's allocator that maps large blocks on their own pages (`src/cli/pages.zig`) and the command's `Io`, which runs the operations the command performs and traps every other (`src/cli/command_io.zig`).
- `bench/` measures the public API. `tools/fixtures/` generates the committed fixtures and `tools/size.zig` checks the CLI binary size.
- `npm/` contains the JavaScript launcher. The release tooling stages its manifest and the scoped launcher and its native platform packages from the build version and target list.
- `skills/uidiff/` documents screenshot capture, comparison and report interpretation for agents.
- `scripts/` contains developer tooling. `scripts/release/` packages the CLI, renders the Homebrew formula and tests the launcher and installers. The installers are `install.sh` and `install.ps1` at the repository root.
- `.github/` contains the release target list and workflows. Dispatch `release.yml` from `main` with a `version` input. The workflow commits that version to `build.zig.zon`, builds the ReleaseSafe matrix shared with CI, creates the tagged GitHub release, mirrors assets to R2 and publishes npm packages through OIDC with provenance. Stable releases also update the Homebrew tap from the published formula asset.
- `tests/compare.zig` registers the comparison scenarios in `tests/compare/`, and `tests/sheet.zig` registers the annotated sheet scenarios in `tests/sheet/`. Both use the public `uidiff` module and the private `uidiff_testing` module. `tests/` runs the installed CLI (`tests/e2e.zig`), decodes the fixtures through the public API (`tests/decode.zig`), and checks source layout, layering, runtime safety, declaration order and, in `tests/source/docs.zig`, that each figure README.md and the uidiff skill restate equals its source constant, in `tests/source/`. It also runs the generator and size checker unit tests. `tests/fuzz/` holds one fuzz target per top-level file, each its own test binary. `tests/fixtures.zig` is the fixture set's root; `tests/fixtures/` holds fixture metadata, the freshness check and the generated images with expected reports. A unit test sits at the end of the file whose code it exercises. A comparison or sheet scenario lives in its area under `tests/compare/` or `tests/sheet/`. Shared test helpers live in `src/testing/`, with committed fixture metadata and sample reads owned by `tests/fixtures.zig`. Private fuzz targets sit beside the code they exercise, including the CLI target over arguments and request lines (one per test binary, since the fuzzer runs only one), and public API fuzz targets live in `tests/fuzz/`.

## Layers

`tests/source/layers.zig` reads the tables in this section. A file imports files of its own layer, except that a file inside a layer's directory never imports the layer's root; it imports another layer only through that layer's root, the first file its row names, and only if its row lists that layer. `std` and `builtin` are always allowed.

| Layer | Paths | May import |
| --- | --- | --- |
| value | `src/value.zig` `src/value/` | |
| codec | `src/codec.zig` `src/codec/` | value |
| diff | `src/diff.zig` `src/diff/` | value |
| annotate | `src/annotate.zig` `src/annotate/` | value |
| report | `src/report.zig` | value |
| pipeline | `src/pipeline.zig` `src/pipeline/` | value, codec, diff, annotate |
| testing | `src/testing.zig` `src/testing/` | uidiff |
| api | `src/root.zig` | value, codec, diff, annotate, report, pipeline |
| cli | `src/cli.zig` `src/cli/` | `uidiff` |
| build | `build/` | value |
| test | `tests/` | `uidiff` |
| tool | `bench/` `tools/` | `uidiff` |

`src/testing/canvas.zig` is `uidiff_test_canvas`, the files of `src/testing/` that the test-only table lists belong to `uidiff`, and the remaining files in `src/testing/` belong to `uidiff_testing`. Scenario runners and fuzz targets use procedural images and fuzz inputs from `uidiff_testing`. The named `fixtures` module describes the committed fixture set. Source unit tests and the private testing module share the named `uidiff_test_canvas` leaf because Zig assigns each source file to one module per compilation.

Named build modules, and the only files that may import them. The `export` row names the files whose exported functions C code calls back.

| Module | Importers |
| --- | --- |
| `png_format` | `src/codec/png.zig` `src/codec/png/` `tests/e2e.zig` `tests/decode.zig` `tools/fixtures/generate.zig` |
| `stb_c` | `src/codec/png/stb.zig` |
| `jpeg_encode_c` | `tools/fixtures/jpeg_generate.zig` |
| `jpeg_c` | `src/codec/jpeg.zig` |
| `webp_c` | `src/codec/webp.zig` |
| `zlib_c` | `src/codec/png/zlib.zig` |
| `stb_write_c` | `tools/fixtures/encode.zig` |
| `webp_encode_c` | `tools/fixtures/encode.zig` |
| `codec_memory` | `src/codec.zig` `src/codec/png.zig` `src/codec/png/` `src/codec/jpeg.zig` `src/codec/webp.zig` `tools/fixtures/encode.zig` |
| `uidiff_test_canvas` | `src/testing.zig` `src/testing/expect.zig` `src/diff.zig` `src/diff/` `src/annotate/` |
| `uidiff_testing` | `tests/compare/` `tests/sheet/` `tests/decode.zig` `tests/e2e.zig` `tests/fuzz/` |
| `fixtures` | `tests/e2e.zig` `tests/decode.zig` `tests/fuzz/` |
| `e2e_options` | `tests/e2e.zig` |
| `cli_options` | `src/cli.zig` `src/cli/command_io.zig` |
| `fixture_cases` | `tools/fixtures/generate.zig` `tools/fixtures/encode.zig` |
| `fixture_jpeg` | `tools/fixtures/jpeg_generate.zig` |
| `fixture_options` | `tests/fixtures/fresh.zig` |
| `required_test_options` | `src/testing/required.zig` |
| `library_options` | `src/root.zig` |
| `export` | `src/codec/memory.zig` |

Only a submodule's facade and implementation files may import its implementation directory. Implementation files cannot import their own facade.

| Submodule root | Implementation directory |
| --- | --- |
| `src/diff/regions.zig` | `src/diff/regions/` |
| `src/diff/regions/rules.zig` | `src/diff/regions/rules/` |
| `src/diff/rows.zig` | `src/diff/rows/` |
| `src/diff/detect.zig` | `src/diff/detect/` |
| `src/diff/span.zig` | `src/diff/span/` |
| `src/annotate/badges.zig` | `src/annotate/badges/` |
| `src/annotate/detail.zig` | `src/annotate/detail/` |
| `src/annotate/sheet.zig` | `src/annotate/sheet/` |
| `src/annotate/drawing.zig` | `src/annotate/drawing/` |
| `src/cli/syntax.zig` | `src/cli/syntax/` |
| `src/cli/run.zig` | `src/cli/run/` |
| `src/codec/png.zig` | `src/codec/png/` |
| `src/codec/jpeg.zig` | `src/codec/jpeg/` |
| `tests/compare.zig` | `tests/compare/` |
| `tests/sheet.zig` | `tests/sheet/` |

Files that only test declarations import, and the only files whose test declarations may import them.

| Test-only file | Importers |
| --- | --- |
| `src/cli/run/answer_lines.zig` | `src/cli/run.zig` `src/cli/run/answers.zig` |
| `src/codec/png/streams.zig` | `src/codec/png/decoder.zig` `src/codec/png/encoder.zig` |
| `src/testing/jpeg.zig` | `src/codec.zig` `src/codec/jpeg.zig` `src/pipeline.zig` |
| `src/testing/required.zig` | `src/root.zig` |

The diff and annotate internals use tiers. Within a layer, a unit imports another only if that unit's tier is lower. Files inside one unit import each other under the rules above. `src/diff.zig` and `src/annotate.zig` sit above their layers' tiers. A tier row's path lies inside a layer's directory, and every Zig file under a layer directory that holds one (today `src/diff/` and `src/annotate/`) belongs to a unit in the table.

| Tier | Paths | Holds |
| --- | --- | --- |
| 4 | `src/diff/span.zig` `src/diff/span/` | Splits the changed span into column groups, walks the bands `rows` aligns them into, gathers moves supported by alignment, compares rows aligned to a gap, holds the evidence one comparison gathers and owns the workspace it reuses |
| 2 | `src/diff/rows.zig` `src/diff/rows/` | Row hashing and aligning a scope's rows: the choice between a compact insertion and the band search, chrome detection and refinement |
| 2 | `src/diff/regions.zig` `src/diff/regions/` | Collecting candidate boxes, flood-filling the change mask into them, the visible edit rules' stage list, retained moves and final ordering |
| 1 | `src/diff/cards.zig` | Card and panel outlines around aligned ink |
| 1 | `src/diff/columns.zig` | The changed column span and its gutter partition |
| 1 | `src/diff/detect.zig` `src/diff/detect/` | Writing the change mask: raster sampling, YIQ color distance, antialiasing and coverage |
| 1 | `src/diff/scope.zig` | The compared pair, the columns one comparison covers and its device-pixel limits |
| 0 | `src/diff/mask.zig` | Change mask cells, band scratch and byte search |
| 0 | `src/diff/pixel.zig` | An image's full column range, a pair's common columns and a rectangle's columns, rows that repeat across a column range, bands a pair shows alike and bands of one paint |
| 4 | `src/annotate/sheet.zig` `src/annotate/sheet/` | Sheet planning and row composition |
| 3 | `src/annotate/badges.zig` `src/annotate/badges/` | Badge placement, routing and drawing |
| 3 | `src/annotate/ribbons.zig` | Gutter ribbons for aligned rows |
| 2 | `src/annotate/detail.zig` `src/annotate/detail/` | A numbered region's detail: its marks, badges, close-ups and focus windows |
| 1 | `src/annotate/drawing.zig` `src/annotate/drawing/` | Row drawing, text, copy and palette |
| 0 | `src/annotate/geometry.zig` | Source and sheet rectangles, pane arrangement and previews; the pane and focus-row metrics, the detail slot width and the gap between detail rows |

## Decoders

The noninterlaced 8-bit RGB, RGBA, grayscale and indexed PNG path uses zlib-ng to inflate scanlines. RGBA rows inflate straight into the pixel buffer, one filter byte ahead per row, and unfilter in place once complete; the other profiles inflate into scratch. Grayscale and indexed rows unfilter in one-byte samples before expansion to RGBA. Indexed images support PLTE and palette tRNS. Grayscale color keys, unusual palettes and out-of-range indices fall back to stb_image. The PNG writer streams through zlib-ng at level 2. stb_image decodes other PNG profiles. Both PNG paths preserve tolerance for CRC and Adler checksum values. libjpeg-turbo decodes 8-bit JPEG with the accurate integer IDCT and fancy chroma upsampling. Its Arm64 build uses C NEON intrinsics. libwebp decodes WebP. The shipped binary builds C decoders for size; tests and fuzzing compile them inside the Zig module, in its mode, so UBSan traps undefined behaviour in Debug and safe builds. Under `zig build test --fuzz` vendored C runs on fuzzed input without coverage feedback: Zig 0.17's fuzzer cannot read clang's coverage tables, so `fuzz_coverage_flags` in `build/codecs.zig` turns clang's instrumentation off, and only the Zig code steers the fuzzer. The shared allocation hooks in `src/codec/memory.zig` charge each decode against its budget. The PNG scanline path charges its pixels and scratch to the caller's budget; only the stb fallback opens stb's budget, sized from the header. The codec registry refuses any format's decoded pixels past the caller's budget right after probing the header, so a sheet's preflight refuses an over-budget input before reading the whole file. JPEG and WebP charge their decoded buffers and scratch allocations against the caller's budget. The file pipeline uses at most one decode worker per comparison for all formats. Both decoders keep their own state and budget. The caller joins the worker and reports a before-side failure first.

`zig build jpeg-fixtures` regenerates the JPEG profiles with the pinned scalar encoder. The test gate verifies both the encoded fixtures and their decoded pixel hashes.

PNG chunk checksums use zlib-ng's CRC-32. On x86_64, zlib-ng detects PCLMULQDQ at runtime and uses its braid kernel as a fallback. Chorba is disabled. On Arm64, zlib-ng uses ARMv8 CRC instructions when the target or runtime CPU supports them. The zlib stream uses Adler-32.

## Interval glossary

- A column interval (`ColumnRange`) starts at x and has a width. A row interval starts at y and has a height. The intervals are half-open, so right is x + width and bottom is y + height. The column card search keeps a left bound and exclusive right bound in `Edge` to use directly as loop endpoints.
- An aligned band stores a row start and row count for each side. The flood fill's `InclusiveSpan` uses inclusive first and last indices on either axis.
- A byte span in the PNG decoder stores its start offset and length.

## Annotation glossary

- Focus is a source window in a panoramic sheet. It may cover several nearby changes.
- Detail is the sheet row for one numbered region.
- Crop maps a source rectangle to its target rectangle on the sheet.
- Zoom is a source-to-sheet scale: a pane's preview scale and the sampling scale used to construct a crop.
- Close-up is the reader-facing name for the paired crops of a detail. The sheet introduces them with “Changes up close”.
- Verbs: `draw` puts marks, crops and panes onto sheet rows, `build` constructs a value such as a label, and `render` makes the whole sheet. `paint` names a screenshot's own pixels, as in `paintClearance`, never drawing onto the sheet.

## Gates

- `zig fmt --check .`
- `zig build test`
- `zig build e2e`
- `zig build test-threaded` on Linux
- `zig build test-png-rows` and `zig build test-x86-fallback` on the CI architectures
- `bash scripts/fuzz.sh` (the inline CLI and PNG targets and each target in `tests/fuzz/`)
- `zig build bench`
- `zig build size`
- `python3 scripts/readme-images.py check` and `python3 scripts/test-readme-images.py` (validate local README image links)
- `python3 scripts/generate-font.py --check` (offline, checked against the pinned atlas digest)
- `zig build -Doptimize=safe` and `zig build test` from an empty dependency and global cache
- `zig build install size -Doptimize=safe -Dtarget=<target>` for each target in `.github/release-targets.json`
- After building the CLI, run `python3 -B scripts/release/test_launcher.py` to check both standalone installers against the packager and exercise the staged npm launcher. Run the offline installer test for your platform, `sh scripts/release/test_install.sh` or `pwsh -File scripts/release/test_install.ps1`.
- `python3 -B scripts/release/test_source_package.py` after the release build to compile the files published by the Zig source package.
- Run `actionlint` and `shellcheck install.sh scripts/release/test_install.sh` for release changes. Before the first automated npm release, each npm package needs a trusted publisher for `release.yml`.

`zig build test` fails when the committed fixtures differ from a fresh generation. `zig build fixtures` regenerates them on the host. `zig build fixture-generator -Dtarget=<target>` builds the generator for a target without running it.

Run `python3 scripts/binary_sections.py <binary>` to record file bytes and code and data section sizes for a release build.

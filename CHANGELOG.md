# Changelog

All notable changes to this project are documented here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-08-21

Initial release.

### Added

- `SplatTools.inspect_file/1` — classify a PLY as `:splat`, `:mesh` or
  `:point_cloud` from its header alone, with splat count, SH bands and record
  size. Cheap on any file size.
- `SplatTools.prepare/3` — validate, convert to SOG, and return everything
  worth persisting, including a derived camera.
- `SplatTools.measure/2` — bounds and a framing camera without converting.
- `SplatTools.Camera` — percentile-based bounds and camera derivation, skipping
  non-finite values.
- `SplatTools.Transform` — a wrapper over `splat-transform` with a real
  timeout, output verification, and errors carrying the command that failed.
- `SplatTools.Error` — structured errors that name the command and quote the
  tool's own output.

# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.5.0] - 2026-12-01

### Fixed
- **Free-text values were turned into booleans** ([#2](https://github.com/jlbyh2o/routeros_api/issues/2)).
  Every value of `"yes"`, `"no"`, `"true"`, or `"false"` was converted to a
  boolean, including in `name`, `comment`, script `source`, and other text
  properties. A comment of `"no"` came back as `false`, which lost the original
  text and crashed callers that treat the field as a string. Only the 445 known
  boolean properties are now converted. The list was built from the output of
  RouterOS 6.42 and 7.25 routers and from the RouterOS 7.25.2 `/console/inspect`
  schema. Properties that are enums in some menus (`enabled`,
  `add-default-route`, `use-peer-dns`, `ppk`, `rp-filter`, ...) are left as
  strings, so a property never mixes booleans and strings.

### Added
- `:coerce` option (default `true`) for connections, pools, and streams, and
  per call for `command/3` and `RouterosApi.Stream.monitor/3`. With `coerce: false`, every
  value is returned as the string RouterOS sent.
- `RouterosApi.Response.boolean_property?/1` reports whether a property is
  converted.

### Changed
- Properties that are not on the boolean list now stay strings. Code that
  relied on a boolean for such a property must compare against the string, or
  call `RouterosApi.Response.coerce_value/2` itself.
- `RouterosApi.Response.coerce_value/2`, which takes the property name,
  replaces `coerce_value/1` (removed). `parse/2`, `parse_sentence/2`, and
  `parse_attribute/2` accept the `:coerce` option.

## [0.4.0] - 2026-12-01

This release fixes several bugs that affect long-running production use.
Upgrading is strongly recommended.

### Fixed
- **Replies were out of sync after any RouterOS error.** RouterOS follows a
  `!trap` with more sentences and a final `!done`, but only the first `!trap`
  was read. The next two commands on that connection received the leftover
  replies: an error, then `{:ok, []}`. Every reply is now read to its `!done`.
- **Dropped connections never recovered.** After a socket error (router reboot,
  network drop) the connection process kept the dead socket, and every later
  command failed with `:closed`. Pooled connections stayed broken until the
  application restarted. The socket is now closed after a failure and the next
  command reconnects. Before sending, the connection also checks whether the
  router has closed the idle socket and reconnects first.
- **Commands could hang forever.** Reads had no timeout, so a router that
  stopped answering blocked the caller (and held a pool connection) forever.
  Commands now have a deadline (`:command_timeout`, default 30 s) and login is
  bounded by `:timeout`.
- **A pool crashed when the router was unreachable at startup**, which could take
  down the application's supervision tree. Pool connections now connect in the
  background and reconnect on demand.
- **`RouterosApi.connect/1` killed the caller on failure** instead of returning
  `{:error, reason}`, because the failing process was linked to it.
- **Pre-6.43 login reported success without logging in.** The router's challenge
  reply was mistaken for success. The challenge-response login is now completed,
  and a rejected password no longer falls through to a second login attempt.
- **Streaming: the next stream could end immediately after a cancel.** Reply
  tags were parsed with the wrong prefix (`=.tag=` instead of `.tag=`), so tag
  filtering never matched. A `/cancel` reply could end the following stream.
  Tags are now matched correctly and the `/cancel` command is tagged.
- `command!/2` raised `UndefinedFunctionError` for socket errors.
- `!fatal` errors now carry the router's reason (e.g. "not logged in") instead
  of "Unknown error".
- Lengths of 2^28 bytes and more (5-byte prefix) are now encoded and decoded.
- Compiles without warnings on Elixir 1.19 and 1.20.

### Changed
- All errors returned by `command/2,3` and `connect/1` are `RouterosApi.Error`
  structs. Socket failures are `:timeout` or `:closed`, rejected credentials
  are `:auth_failed` (previously wrapped in `:connection_failed`), and
  connection failures keep the underlying reason in `details.reason`.
  `:trap` errors include the RouterOS `:category` in `details` when present.
- `RouterosApi.StreamConnection.cancel_stream/2` (and `RouterosApi.Stream.cancel/2`) now waits for the
  router to confirm the cancellation, and a cancelled stream no longer sends
  `{:stream_error, ref, %Error{message: "interrupted"}}`.
- A stream is cancelled when the process that started it exits.
- Stream connections stay in active mode, so a dropped connection is noticed
  while idle.
- `RouterosApi.Stream.monitor/3` honors the `:timeout` option (idle timeout).
- `RouterosApi.disconnect/1` and `RouterosApi.Stream.disconnect/1` return `:ok` for an already stopped
  connection.
- Sentences are written with a single socket write.
- TCP and TLS sockets are told apart with `is_port/1` instead of matching the
  internal `:sslsocket` record, whose shape varies between OTP releases.
- Requires Elixir 1.15 or later.
- Updated `nimble_pool` to 1.2 and `telemetry` to 1.4.

### Added
- `:command_timeout` option, and a per-call `:timeout` option for `command/3`.
- `:pool_timeout` option for pooled commands; a busy pool returns a `:timeout`
  error instead of exiting the caller.
- `RouterosApi.Config`, which hides the password from `inspect/2`, logs, and
  crash reports.
- `RouterosApi.Connection.start_link/2` with `connect: :async`.

## [0.3.0] - 2025-12-09

### Added
- **Streaming API for Live Monitoring**
  - `RouterosApi.Stream` module for consuming continuous data streams
  - `RouterosApi.StreamConnection` GenServer for async socket handling
  - Support for commands like `/interface/monitor-traffic`
  - Elixir Stream integration via `Stream.resource/3`
  - Automatic cleanup on stream halt
  - Tag-based command identification for cancellation

- **Protocol Extensions**
  - `RouterosApi.Protocol.Streaming` module for streaming support
  - Partial buffer parsing for async data reception
  - `set_active_once/1` for socket mode switching
  - `close_socket/1` helper function

- **Stream Telemetry Events**
  - `[:routeros_api, :stream, :connect, :start|:stop|:exception]`
  - `[:routeros_api, :stream, :start]`
  - `[:routeros_api, :stream, :stop]` with duration and data count

- **New Error Types**
  - `:stream_cancelled` - Stream was cancelled
  - `:stream_error` - Error during stream processing

- **Response Module Enhancement**
  - `sentence_type/1` helper function

### Changed
- Made `RouterosApi.Protocol.socket_send/2` and `RouterosApi.Protocol.socket_recv/3` public
- Updated documentation with streaming examples
- **Fixed**: Stream messages now sent to consuming process, not the process that called `monitor/3`
  - Streams can now be safely passed between processes or consumed in Tasks
  - The stream command is deferred until the stream is first consumed

## [0.2.0] - 2025-01-16

### Added
- **Connection Pooling** with NimblePool
  - Configurable pool size
  - Automatic health checks
  - Connection recovery
  - Supervision support

- **Telemetry Integration**
  - Connection events (start, stop, exception)
  - Command events (start, stop, exception)
  - Pool events (checkout, checkin)
  - Rich metadata for monitoring

- **Helper Functions** (`RouterosApi.Helpers`)
  - `list_interfaces/1` - List all interfaces
  - `get_interface/2` - Get specific interface
  - `list_ip_addresses/1` - List IP addresses
  - `add_ip_address/3` - Add IP address
  - `remove_ip_address/2` - Remove IP address
  - `get_system_resource/1` - Get system information
  - `get_identity/1` - Get router identity
  - `set_identity/2` - Set router identity
  - `list_firewall_rules/1` - List firewall rules
  - `list_dhcp_leases/1` - List DHCP leases
  - `reboot/1` - Reboot router

- **RouterOS 7.x Support**
  - Plain text authentication for RouterOS 6.43+
  - Automatic fallback to MD5 for older versions
  - Tested with RouterOS 7.12.1

- **Comprehensive Testing**
  - 109 tests (all passing)
  - Integration tests with real router
  - SSL/TLS integration tests
  - Pool tests
  - Telemetry tests
  - Helper function tests

- **SSL/TLS Support**
  - Full TLS/SSL connection support
  - Self-signed certificate support
  - Tested with RouterOS 7.12.1 on port 8729
  - Connection pooling works with TLS
  - All helpers work over TLS

### Changed
- Enhanced error handling and reporting
- Improved documentation with more examples
- Updated README with pooling and telemetry examples
- More conservative versioning (0.2.0 instead of 1.0.0)

### Fixed
- Protocol length decoding for all byte ranges
- Reply sentence (!re) handling
- Authentication compatibility with RouterOS 7.x
- SSL socket handling in Protocol module (send/recv)

## [0.1.0] - 2025-01-15

### Added
- Initial release (MVP)
- Binary protocol implementation for MikroTik RouterOS API
- Support for plain TCP connections (port 8728)
- Support for TLS connections (port 8729)
- MD5 challenge-response authentication
- Response parsing to Elixir maps
- Error handling with custom error struct
- Command execution with query filters
- Boolean type coercion
- Comprehensive documentation

[Unreleased]: https://github.com/jlbyh2o/routeros_api/compare/v0.5.0...HEAD
[0.5.0]: https://github.com/jlbyh2o/routeros_api/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/jlbyh2o/routeros_api/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/jlbyh2o/routeros_api/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/jlbyh2o/routeros_api/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/jlbyh2o/routeros_api/releases/tag/v0.1.0


# North-Zen fork of modbus-swift (this repository: swift-modbus-nio)

Origin: https://github.com/3a4oT/modbus-swift (Apache-2.0, Petro Rovenskyi), tag 1.0.2, commit `7130151`.
Remote `upstream` points at the original. Upstream history is untouched; every change below
is one commit so it can be sent back as a pull request.

Why: the swift-edge-gateway needs a pure-Swift Modbus/TCP client (no blocking C call). The upstream package fits,
but a source review and socket-level tests found defects that matter for a gateway.

## Changes (one commit each)

1. `test:` socket-level integration tests against a scripted in-process slave (`Tests/.../Client/TCP`), plus fuzz tests for the
   frame decoder and parsers. Upstream had no test of the TCP client over a real socket other than the pymodbus/Docker reference tests.
2. `fix(ModbusKit)`: serial mode (the default) did not exclude concurrent callers. Each caller wrote its request at once and
   replaced the single pending promise, so callers got each other's frames (`transactionIdMismatch`) or timed out.
   Serial mode is now a cancellable FIFO gate (`Transport/FIFOGate.swift`) in front of the transaction-id handler. Pipelining unchanged.
   (TLS and UDP: items 9 and 10 below.)
3. `fix(ModbusSerial)`: removed `lastError!` and `baseAddress!` force-unwraps.
4. `build:` platform floor macOS 15 / iOS 18 (was OS 26: nothing in the code needs it beyond `Synchronization.Mutex`);
   `TLS` package trait (default on) so `traits: []` consumers do not link swift-nio-ssl.
5. `perf(ModbusKit)`: per-request timeout is a one-shot event-loop task (was a task group + `Task.sleep` per request), and the
   response handler is looked up once per connection. Non-`ModbusClientError` failures (decoder error, dropped channel) now surface
   as `.ioError` instead of being reported as `.timeout`.

Second round (this branch `north-zen/fix-total`; commit subjects, in order; labels: **Terukur** = measured here,
**Terverifikasi dari source** = read in the source, **Hipotesis** = plausible, not proven, **Penilaian** = judgement):

6. `chore: remove non-Swift code`. See "Repository policy" below. Includes the loss of pymodbus interop tests.
7. `test: fix intermittent ResponseHandler hang`. Root cause: a **test race, not a production bug in the handler**.
   `ResponseHandlerAsyncTests` start `waitForResponse` with `async let` and then deliver the response after one
   `testingEventLoop.run()`. The child task may not have installed its promise yet; serial mode discards a response that
   has no waiter, so the test then waits forever (**Terukur**: 3 hangs in 30 runs of the ResponseHandler suites before the
   fix, 2 in 60 of the async suite alone; the sync suite had 0 in 40). Fix: tests wait until `pendingCount == 1`.
   After the fix: see "Test results". Impact for the gateway: none from the test itself. The mechanism is real though:
   upstream's serial path (TCP and TLS) wrote first and registered the waiter afterwards, so a reply that beat the
   registration was dropped and surfaced as a timeout (**Hipotesis**: derived from the source and the handler-level
   behaviour; not reproduced end to end over a socket). The gateway's TCP path has registered-before-write since
   commit "serialise serial-mode requests with a FIFO gate".
8. `fix: reject address + count > 65536 locally`. All read/write-multiple APIs of TCP, TLS, UDP, RTU, ASCII, including
   FC 0x17 on both ranges. Additive `ModbusLimits.addressRangeViolation(address:count:)`. Behaviour change: such calls
   now throw `.invalidParameter` (before: sent, device answered illegal data address, or wrapped). Also: UDP FC 0x17
   validated the write part against 123 instead of 121 registers (**Terverifikasi dari source**).
9. `fix(ModbusKit): serialise ... ModbusTLSClient`. Same defect as the TCP client. **Terukur**: a scripted Modbus/TLS slave
   (throwaway certificate generated in the test with swift-certificates, no key in the repository) with 32 concurrent
   callers fails on the old code with `transactionIdMismatch` and passes after. The dead serial waiter is removed from
   the TCP client too. Test-only dependencies swift-certificates and swift-crypto were added (TLS trait): in a consumer build
   they are not fetched (**Terukur**: not in `.build/checkouts`).
10. `fix(ModbusKit): UDP client ...` three defects found by the first real-socket UDP tests (**Terukur**):
   a silent slave never produced `.timeout` (the request hung: its task group waited on a non-cancellable future), 16
   concurrent callers crashed the test process (cause assumed to be NIO's promise-leak check, **Hipotesis**), and a reply
   arriving before `receive()` was dropped. Now: bounded inbox + cancellable waiter with an event-loop timeout, a
   FIFO gate per request, stale datagrams (old transaction id) discarded within the request's deadline.
11. `fix(ModbusSerial): concurrent callers interleaved on the wire`. `SerialPortActor.transaction` awaits flush, write,
   T3.5 sleep and read; an actor is reentrant at each await. **Terukur**: pseudo-terminal test with 8 concurrent
   readers failed (`crcError`, 14.5 s) before, passes (about 1 s) after. New `SerialGate`. RTU and ASCII share the actor.
12. `fix(ModbusKit): TCP/TLS client never noticed a connection closed by the peer`. State stayed `.connected`, so
   `ensureConnected()` never reconnected (**Terukur**: test failed before). Now `closeFuture` moves the state to
   `.disconnected`. Impact for the gateway: after a device power cycle or an idle drop, the next request now reconnects
   by itself (strategy `.immediate` or backoff) instead of failing with `notConnected` until someone calls `connect()`.
   (TLS shares the code, but only TCP has a dedicated test.)
13. `build: fix Swift 6 Sendable/unused-result warnings`. `syncOperations` for handler setup.
14. `build: package name swift-modbus-nio`. Manifest `name:` only; products unchanged. SwiftPM identity follows the URL
   (**Terukur**: a consumer package depending on the repository by URL and revision resolves
   `.product(name: "ModbusKit", package: "swift-modbus-nio")`; `package: "modbus-swift"` fails with "unknown package";
   if the checkout directory is named `src` the identity is `src`).
15. `docs: README`. Rewritten; all Swift snippets compiled in the consumer package (default traits and `traits: []`).
16. `ci:` Linux matrix (swift:6.2, swift:6.4.3) and a no-TLS build. Syntax checked by parsing the YAML; `actionlint`
   was not available, so GitHub has not run it. The upstream SwiftFormat and macOS jobs were dropped (fork code is not
   SwiftFormat-clean; no macOS runner used).

Third round:

17. `fix(ModbusKit): UDP ignores datagrams from other source addresses`. The socket is unconnected, so any host that could
   reach the ephemeral port and guess the transaction id could answer in the device's place. `NIOUDPResponseHandler` now
   takes the device address and drops everything else. **Terukur**: a test slave that answers first from a second socket
   (different port, last data byte flipped) and then from the real one; the client returns the real values.
   Behaviour change: a device that replies from a different port than it was addressed on (NAT-style or multi-homed
   setups) is no longer accepted (**Penilaian**: rare for Modbus/UDP, which replies from the same endpoint).
18. `fix(ModbusSerial): write() has a deadline`. The descriptor is blocking, so `write(2)` on a full output buffer pinned the
   thread, and `timeout:` was ignored. `write` now switches to non-blocking for the call, waits in `poll(POLLOUT)` and
   throws `.writeTimeout` at the deadline; the flags are restored afterwards. **Terukur** (pty, Linux): writing 4 MB to a
   pty whose master is never read throws `.writeTimeout` in about 0.6 s with a 500 ms deadline; a normal frame still
   round-trips. Not measured: the same test against the old code (it hung for more than 20 minutes and was killed, but
   which of the two new tests hung was not isolated). Real RS-485 hardware: untested.

API compatibility for the gateway (ModbusKit TCP, FC03/FC06): no signature changed. Behaviour changes: item 8 (range
rejection), item 12 (reconnects), item 10 (UDP only). Item 14 changes only the manifest name.

## Test results (Linux aarch64, official images, `swift test`)

| | swift:6.2 (6.2.4) | swift:6.4.3 |
|---|---|---|
| Tests | 726 passed, 0 failed, 0 skipped (59 suites) | 726 passed, 0 failed, 0 skipped (92+348+286 per target) |
| TLS trait off (`--disable-default-traits`) | 708 passed (TLS tests compiled out) | not run |
| Warnings from our code | none | none |
| Remaining warnings | 2, deprecated NIOSSL `.file(...)` in `ModbusTLSConfigurationTests` (upstream test) | same 2 |
| New 6.4-only diagnostics | n/a | none found: the unique warning set was identical on both before the cleanup |
| ResponseHandler suites, consecutive runs | 6.2: 60 of 60 ok, 0 hangs (final tree) plus 100 of 100 ok on the fix commit (before the fix: 3 hangs in 30) | 6.4.3: 60 of 60 ok, 0 hangs (final tree) |

Third round (items 17-18), Linux aarch64, swift:6.2: 729 tests, 727 passed. The two failures are environmental:
`TCPClientTests` "Connect to non-existent host" and `ModbusTLSClientTests` "Connection to invalid host" expect `192.0.2.1`
(TEST-NET-1) to be unreachable, but in this podman VM a TCP connect to 192.0.2.1:502 and :802 succeeds (**Terukur**, bash
`/dev/tcp`). The code under test was not changed; the same tests passed in the earlier run on this VM.

Before the fixes (baseline, `020f5ff`): 6.2: 776 tests, 73 issues (the pymodbus integration tests *fail*, they do not skip,
when no Docker server is up); 6.4.3: the first full run hung (5+ minutes at 0.2 % CPU in the ResponseHandler suites, killed).
Throughput numbers are not part of this: the podman machine is shared. macOS, x86_64 and iOS are untested.

## Known gaps (not fixed, with reason)

- **No pymodbus (or other third-party) interop tests** any more (see Repository policy). A real loss: only what we script is tested.
- **TLS**: certificate verification, mTLS and TLS alerts are no longer exercised (they were only tested through the removed
  Docker server). The scripted TLS tests use `.makeInsecureClientConfiguration()`. Reconnect-after-drop has no TLS-specific test.
- **POSIX serial**: `read` is still a blocking `read(2)` with VTIME on the actor's thread (bounded by the timeout, at most
  25.5 s, **Terverifikasi dari source**); `write` is bounded since item 18. The pty tests cover the Linux termios path
  only; the macOS `posix_openpt` branch of the test helper was not run.
- **ModbusCore public builders** (`buildWriteMultipleRegistersPDU`, RTU/ASCII equivalents, FC 0x17) trap on integer
  overflow (`UInt8(values.count * 2)`) if a caller passes more than the protocol limit directly. The clients validate
  first, so client users are safe; direct users of ModbusCore are not (**Terverifikasi dari source**; fixing means a
  throwing signature, an API break).
- **TCP/TLS `close()` while `connect()` is in flight** (state `.connecting`): close may finish before connect sets
  `.connected`, leaving an open channel (**Hipotesis**, from reading; not tested). Connect-timeout detection matches the
  error text (`"timed out"`), which is brittle.
- **`ModbusResponseHandler` `.serial` mode** (`waitForResponse`) is no longer used by production code; it keeps the
  register-after-write race by design and exists for upstream API/test compatibility.
- `registerRequest` copies the pending dictionary on every call (performance only, small maps).
- SwiftFormat lint is not run (the tool is not in the images); new code is not guaranteed to match `.swiftformat`.
- macOS, x86_64, iOS, real RS-485/Modbus hardware: untested.

## Repository policy: Swift and C only (commit `chore: remove non-Swift code`)
Removed from the repository: `docker/pymodbus-server/reference_server.py`, `docker/pymodbus-tls-server/tls_reference_server.py`,
`Scripts/install-hooks.sh`, `docker/pymodbus-tls-server/generate_certs.sh`, both Dockerfiles, `docker-compose.yml`, the committed
test private keys and certificates (`docker/pymodbus-tls-server/certs/*`), and `Tests/ModbusKitTests/Integration/Reference/**`
(`PymodbusIntegrationTests`, TLS tests that needed the Docker server). The CI `integration` job and the devcontainer
docker feature were removed with them.

**Real loss, stated plainly:** interoperability against the pymodbus reference implementation (TCP and TLS, all function
codes, exception paths, pipelining) is no longer tested. Replacement coverage is the scripted Swift slave
(`Tests/.../Client/TCP/TestSlave.swift`) which tests only what we script, so it cannot find disagreements with how
a third-party stack interprets the spec. In the old state those tests also failed (not skipped) on any machine without
Docker: 73 issues in a run without the server (Terukur, Swift 6.2.4).

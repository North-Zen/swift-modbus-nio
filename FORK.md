# North-Zen fork of modbus-swift

Origin: https://github.com/3a4oT/modbus-swift (Apache-2.0, Petro Rovenskyi), tag 1.0.2, commit `7130151`.
Branch `north-zen/main`; remote `upstream` points at the original. Upstream history is untouched; every change below
is one commit so it can be sent back as a pull request.

Why: the swift-edge-gateway needs a pure-Swift Modbus/TCP client (no blocking C call). The upstream package fits,
but a source review and socket-level tests found defects that matter for a gateway.

## Changes (one commit each)

1. `test:` socket-level integration tests against a scripted in-process slave (`Tests/.../Client/TCP`), plus fuzz tests for the
   frame decoder and parsers. Upstream had no test of the TCP client over a real socket other than the pymodbus/Docker reference tests.
2. `fix(ModbusKit)`: serial mode (the default) did not exclude concurrent callers. Each caller wrote its request at once and
   replaced the single pending promise, so callers got each other's frames (`transactionIdMismatch`) or timed out.
   Serial mode is now a cancellable FIFO gate (`Transport/FIFOGate.swift`) in front of the transaction-id handler. Pipelining unchanged.
   Not applied to `ModbusTLSClient` (same pattern, not used by the gateway; a follow-up).
3. `fix(ModbusSerial)`: removed `lastError!` and `baseAddress!` force-unwraps.
4. `build:` platform floor macOS 15 / iOS 18 (was OS 26: nothing in the code needs it beyond `Synchronization.Mutex`);
   `TLS` package trait (default on) so `traits: []` consumers do not link swift-nio-ssl.

## Not changed / known gaps
- `address + count > 65536` is not rejected locally (the device answers illegal data address).
- UDP and Serial clients have no socket-level tests added here. TLS client untouched except for the trait gate.
- Upstream reference tests need the pymodbus Docker server (`docker-compose.yml`); not run here.

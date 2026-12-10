# AGENTS.md

This file provides guidance to coding agents (Codex, Claude Code, etc.) when working with code in this repository.

## Project Overview

OpenWatt is an industrial/IoT communications router and automation platform written in D. It functions as a programmable gateway that bridges diverse industrial protocols (Modbus, MQTT, Zigbee, CAN, HTTP, etc.) with a runtime console for configuration, monitoring, and automation.

**Key differentiators:**
- Runtime configuration via console commands (not config files)
- Targets both desktop and embedded microcontrollers (ESP32, STM32, RISC-V)
- Uses custom `@nogc nothrow` runtime (uRT) instead of D standard library
- Protocol-agnostic packet routing with unified interface abstraction
- Hierarchical data model (Device → Component → Element) for runtime state

## Build System

Makefile-based build supporting multiple D compilers and cross-compilation to various platforms.

### Common Commands

```bash
# Basic builds
make                                   # Debug build with DMD (default)
make COMPILER=ldc CONFIG=release       # Release build with LDC (recommended for production)
make clean                             # Clean build artifacts

# Special platform builds
make PLATFORM=routeros CONFIG=release  # MikroTik RouterOS (ARM64 + container)
make PLATFORM=esp32                    # ESP32 embedded target
make PLATFORM=k210                     # K210 RISC-V microcontroller

# Cross-architecture builds (set ARCH directly)
make ARCH=arm64 OS=linux               # Generic ARM64 Linux build
make ARCH=riscv64                      # Generic RISC-V 64-bit build

# Module selection
make explain-modules                   # Print the selected modules and why each is in
make MODULES="l2 ip dhcp_client"       # Replace the application list (here: L2 fabric plus IPv4 node)
make PLATFORM=bk7231n WITH=mqtt WITHOUT=rdp  # Add to and remove from the default set
make modlint                           # Check the code against modules.mk (--report lists the seams still open)
make windows-props                     # Regenerate build/windows.props after a modules.mk change
make PLATFORM=bl808                    # BL808: M0 (the network node) with D0 appended; D0=0 leaves D0 out

# Testing
make CONFIG=unittest                    # Build with unit tests enabled
./bin/x86_64_linux_unittest/openwatt_test   # Run unit tests (adjust platform as needed)
```

**Build variables:**
- `COMPILER`: `dmd` (default, fast compilation), `ldc` (best optimization), `gdc` - auto-selects LDC for cross-compilation
- `CONFIG`: `debug` (default), `release`, `unittest`
- `PLATFORM`: Auto-detected from host if unspecified. Values: `windows`, `linux`, `routeros`, embedded targets (`esp32`, `k210`, `cortex-a7`, etc.)
- `ARCH`: Target architecture (`x86_64`, `arm64`, `riscv64`, etc.) - auto-detected or set by PLATFORM
- `OS`: Target OS (`windows`, `linux`, `freertos`) - usually auto-detected
- `MODULES`, `WITH`, `WITHOUT`: module selection. [modules.mk](modules.mk) is the registry: every key is a module. A plain require is brought along (`tcp`, `profile`): selecting the module pulls it in, and `WITHOUT` of it is an error naming the chain. `x!` is a deal-breaker (`ble!` for `tesla_vehicle`, `i2c!` for `sfp`, `inet6!` for `ipv6_ra`, `spi!` for `smartevse`): x must come from the lists, `WITH` or another module's bring-along, is never pulled in, and a module named on the command line or in the application whose deal-breaker is missing is an error naming the chain. `x?` is optional: x comes with its bring-alongs when none of them is excluded and none lacks a deal-breaker, and is skipped otherwise. Driver-on-driver and "only if x was chosen" requires are deal-breakers; libraries are brought along. A group such as `wifi`, `node`, `endpoint` or `full` is a module with no files whose members are its requires, and lists only what it means to contain. A transport such as `udp` or `tcp` adapts to the carriers in the set (`ethernet`, `inet`, `inet6`) and requires none; with no carrier in the set make warns and the module does nothing. Make compiles all of `src/` and passes each key in the set as `-version=<key>`; a module's files open with `version (<key>):`, so a module outside the set compiles to nothing. `explain-modules` prints the set and why each module is in.
- The set merges two lists. `PLATFORM_MODULES` is the platform's: each platform folder's `platforms/<platform>/platform.mk` names the drivers its silicon has and urt drives (`serial`, `i2c`, `spi`, `gpio`, `wpan`, `ethernet`, `wifi`, `ble`, ...) and the filesystem backend the root mounts (`hostfs` on the hosts, `littlefs` on ESP32 and BL808, `tuya_uf` on BK7231N), never software. A board's platform is the folder it sits in, and its `board.mk`, read after `platform.mk`, edits that list in plain make to what is wired (`PLATFORM_MODULES += sfp`, `PLATFORM_MODULES := $(filter-out i2c gpio ble littlefs,$(PLATFORM_MODULES)) smartevse spiffs`); it names `BOARD_PLATFORM` only where the folder holds several chips (`stm32`). `APP_MODULES` is the application, made of groups: `full` on a dev kit, a smaller one a `platform.mk` names where `full` does not fit (`endpoint crypto` on the smallest ESP32 parts, `node inet dhcp` on BK7231N), and whatever a board names (`node ip ipv6 dhcp_client web` on smartevse-v30). The application groups include `switch` (`node ip dhcp_client`: the L2 fabric with a management address), `router` (`switch ipv6 gateway`), `gateway` (`ip_forward dhcp_server ipv6_ra?`), `endpoint` (every software module but the gateway's) and `full` (`endpoint gateway crypto`). `MODULES` on the command line replaces the application list and keeps the platform's; `WITH` adds to the set and `WITHOUT` removes from it. `MODULES` is never read from the environment, and `PLATFORM_MODULES` and `APP_MODULES` are set only by the makefiles. An entry of either list whose requires `WITHOUT` removed gives way to the requires that remain, a platform entry whose deal-breaker is missing is skipped (`sfp` without `i2c`), while a module named on the command line is an error naming the chain. Crypto: `crypto` is a group of the crypto modules (`aes_gcm? ecdsa?`), and `full` includes it. Consumers require what they use: `tesla_vehicle` takes `ble! aes_gcm ecdsa`, so `tesla_vehicle` comes in, bringing its crypto, where the platform lists `ble`. `tls` brings `ecdsa` along. urt backs EC crypto only with mbedTLS or Windows CNG, so where urt's build has no `MbedTLS` version and the target is not Windows (STM32, RP2350, BK7231N, IPQ4018, IPQ6010, MT7621 bare metal, or `USE_MBEDTLS=0`) `features.mk` adds `ecdsa` to `WITHOUT`, which skips `tls` and `tesla_vehicle`; a `WITH` or command-line `MODULES` that needs `ecdsa` keeps it, and then any optional consumer the set satisfies comes too, building urt's ECDH and PKI calls that `assert(false, "TODO: ...")` at runtime. AES-GCM has a software path and builds everywhere. The ports without mbedTLS refuse a forced `USE_MBEDTLS=1`. Drivers never join a group (`can` stays in `endpoint` because it also runs over a serial adapter), supporting software such as `profile` and `tcp` comes in through requires, and a new protocol joins a group, never a platform file. `WITH` may name any driver; one the chip cannot drive is urt's to refuse at compile time. A unittest build adds every driver, compiled against urt's stubs. A filesystem backend brings `fs` along, and `http_files` takes `fs!`, so a platform with no backend builds neither. `tuya_uf` links Tuya's UF library, so BK7231N lists it only when `BK_TUYA_UF_LIB` gives the archive, and selecting it without one is an error. A board swaps the backend by editing the list, the command line with `WITHOUT=tuya_uf WITH=littlefs`. ESP-IDF links one backend, so `littlefs` and `spiffs` together there is an error naming the platform's to leave out; elsewhere several may be in, the root mounting the first of hostfs, littlefs, spiffs and tuya_uf and the others mounting by name. A Linux unittest build adds `littlefs`. The legacy flags (`FEATURES`, `HEADLESS`, `MODBUS`, `HTTP_CLIENT`, `HTTP_FILESERVER`, `IPV6`, `GATEWAY`, `RDP`, `SFP`), `PLATFORM_WITHOUT` and `BOARD_WITHOUT` are gone; setting one is an error naming its replacement.
- `TINY`: `0`/`1`, set by [third_party/urt/platforms.mk](third_party/urt/platforms.mk) for <~350KB-RAM / <2MB-flash targets. Forces `-Oz` under LDC, strips verbose strings, drops heavy helpers. It selects no modules.

**Output directories:**
- Special platforms: `bin/$(PLATFORM)_$(CONFIG)/` (e.g., `bin/routeros_release/`)
- Generic platforms: `bin/$(ARCH)_$(OS)_$(CONFIG)/` (e.g., `bin/arm64_linux_release/`)

**Special platform: `routeros`**
- Builds statically-linked ARM64 binary for MikroTik RouterOS
- Automatically packages binary into minimal Alpine-based container
- Provides additional targets: `routeros-container`, `routeros-tar`, `routeros-clean`
- Requires Docker or Podman for container builds
- See [docs/MIKROTIK_DEPLOYMENT.md](docs/MIKROTIK_DEPLOYMENT.md) for deployment guide

Windows users can alternatively use Visual Studio or MSBuild with `openwatt.sln`.

## Architecture: The Big Picture

### Layered System Design

OpenWatt is organized into four layers, each with distinct responsibilities:

```
┌─────────────────────────────────────────┐
│  Apps Layer (src/apps/)                 │  High-level business logic
│  - Energy management, automation        │
├─────────────────────────────────────────┤
│  Protocol Layer (src/protocol/)         │  Protocol implementations
│  - Modbus, MQTT, Zigbee, HTTP, etc.     │
├─────────────────────────────────────────┤
│  Router Layer (src/router/)             │  Packet routing infrastructure
│  - Interfaces, Streams, Ports           │
├─────────────────────────────────────────┤
│  Manager Layer (src/manager/)           │  Core runtime system
│  - Console, Collections, Device model   │
└─────────────────────────────────────────┘
```

### Key Architectural Concepts

#### 1. Runtime Console Configuration

**Critical distinction:** OpenWatt is NOT configured via static config files. Instead, `conf/startup.conf` contains a script of **console commands** that are executed line-by-line at startup.

Commands use hierarchical paths like `/interface/modbus/add name=inv stream=tcp1`. The console provides:
- Command registration via scopes (`/system`, `/interface`, `/protocol`, etc.)
- Automatic command generation for Collections (`add`, `remove`, `get`, `set`, `print`)
- Tab completion and command history
- Remote access via Telnet

**Example workflow:** To add a Modbus interface, you'd execute:
```
/stream/tcp-client add name=tcp1 remote=192.168.1.100:502
/interface/modbus add name=inv stream=tcp1 protocol=rtu
```

These commands create runtime objects managed by the Collection system.

#### 2. Collection System: Type-Safe Object Management

Collections are the backbone of runtime object management. Key features:

- **Type-safe containers**: `Collection!Type` wraps `Map!(String, BaseObject)`
- **Automatic CLI generation**: Collections auto-generate `/add`, `/remove`, `/get`, `/set`, `/print` commands
- **Property synthesis**: Compile-time reflection extracts getters/setters into a property system
- **Lifecycle management**: Objects flow through state machine (Validate → Starting → Running → Stopping)
- **Observable pattern**: State changes propagate to subscribers

**Code locations:**
- [src/manager/collection.d](src/manager/collection.d) - Collection implementation
- [src/manager/base.d](src/manager/base.d) - BaseObject state machine
- [src/manager/console/collection_commands.d](src/manager/console/collection_commands.d) - Auto-generated commands
- [src/manager/console/argument.d](src/manager/console/argument.d) - Argument type conversion for CLI

**Example:** When you register a `Collection!ModbusInterface`, the console automatically creates:
- `/interface/modbus/add` - Create new interface
- `/interface/modbus/remove` - Remove interface
- `/interface/modbus/get` - Get property value
- `/interface/modbus/set` - Set property value
- `/interface/modbus/print` - List all interfaces

**Property type support:** The property system automatically converts CLI arguments to typed properties via `convertVariant()` functions in [src/manager/console/argument.d](src/manager/console/argument.d). Supported types include:
- Primitives: `bool`, integers, floats, strings
- Time types: `Duration` (with unit parsing: "5min", "30s"), `SysTime` (ISO-8601 date-times: 2026-08-10T12:00:00)
- Complex types: enums, arrays, Collection references (BaseObject, Device, Component, Stream, Interface)
- Custom types can be added by implementing `convertVariant()` function

#### 3. BaseObject State Machine

All managed objects inherit from `BaseObject` and follow a lifecycle state machine with exponential backoff on failure:

```
Validate → Starting → Running
              ↓          ↓
          InitFailed   Failure
              ↓          ↓
           (backoff)  Stopping → Disabled/Destroyed
```

**States:**
- `Validate`: Check if configuration is valid
- `Starting`: Execute `startup()` (may be async, return `Continue`)
- `Running`: Normal operation, `update()` called each frame
- `Failure`: Shutdown and retry with exponential backoff (100ms → 60s)
- `Stopping`: Execute `shutdown()` before transitioning to Disabled/Destroyed

**Key methods to override:**
- `validate()`: Return true if config is valid
- `startup()`: Initialize resources (return `Complete`, `Continue`, or `Error`). The state machine
  re-drives it while Starting, so async bring-up and its timeouts live here.
- `shutdown()`: Clean up resources (must not fail)
- `update()`: DEPRECATED per-frame polling. Existing overrides are migration debt; do NOT add new
  ones. Use the event-driven mechanisms below.

See [src/manager/base.d:325-495](src/manager/base.d#L325-L495) for state machine implementation.

##### Event-Driven Operation (no polling!)

OpenWatt is event-driven. New code never polls; work is initiated by data arrival, state signals,
timers, and completion callbacks:

- **Bytes push**: install `stream.rx_handler(&handler)` (release it in `shutdown()`); the reactor
  delivers data the moment it arrives. It is the only way bytes leave a stream, and bytes that
  arrive with no handler installed are not kept: TCP holds them in its window, a device drops
  them. A filter installs its handler on the inner stream only while it has a consumer itself. A
  source with no receive event overrides `rx_poll_interval()` and `poll_rx()`.
- **Packets push**: subscribe to the interface with a `PacketFilter`; handlers fire on dispatch.
- **State pushes**: subscribe `StateSignal` handlers; never poll `dependency.running` (see
  ObjectRef section below).
- **Time-driven logic schedules timers**: `g_app.schedule(when, &handler)` and
  `g_app.cancel(&handler)` (one-shot, main thread only) drive timeouts, retries, probes, and
  sampling cadence. The 1s `heartbeat()` hook is only for coarse periodic supervision such as rate
  counters, and fires only while Running.
- **Interrupts ring a doorbell**: an ISR or a foreign thread calls `ring_from_isr()` / `ring()` on
  a doorbell its module registered in `init()` with `register_doorbell()`; the next event flush
  runs the handler once for every ring before it. A ring is never refused, so it needs no retry
  path. Never post an event from an ISR.
- **TX is self-clocking**: transmit on submission when the link is idle; send the next queued item
  from the completion event (ack callback, prompt, response), never from a tick.
- **Bulk output is pulled**: a producer whose output grows with the data answers the stream's
  `tx_handler` page requests (console commands: `session.feed_output`, tables: `TablePrint`);
  it never formats the whole output into one buffer, and returns at its next yield point once the
  request's deadline has passed.

##### ObjectRef and Dependency Management

When a BaseObject holds a reference to another BaseObject (e.g., an interface referencing its stream, or a binding referencing its client), use `ObjectRef!Type` instead of a raw pointer.

`ObjectRef!T` stores a single `CID` — a hash of the target's `(name, type_index)`. Every dereference looks up the CID in the global `CollectionTable`, so the ref tracks the underlying entry rather than caching a pointer:

- **Destruction tombstones the entry**: The CID slot stays, its `value` is nulled. `_ref.get` returns null, `_ref !is null` is false (via `alias get this`).
- **Recreation auto-rebinds**: A new object with the same name and type hashes to the same CID, populating the same slot. The ref points at the new object — no explicit reattach call.

**Offline detection via state subscriptions**: Don't poll `!dependency.running` in `update()` — this misses offline→online bounces between update cycles. Subscribe to `StateSignal.offline` on the dependency and call `restart()` from the handler.

**Link detection**: interfaces also signal `link_up` / `link_down`. Most have a link exactly while running; one that tracks carrier apart from its lifetime (an SFP port) runs dark and signals the carrier alone, and a running interface always signals `link_down` before it goes. Whatever depends on the medium (a DHCP lease, RA, a cached egress) waits for `link_up` in `startup()` and restarts on `link_down`; whatever only holds the object handles `offline`.

**Subscription lifecycle rule**: Subscribe at the end of `startup()`, unsubscribe in `shutdown()`. Track with an explicit `_subscribed` flag (placed in struct padding). The flag ensures visibly symmetrical bookkeeping — every subscribe has a matching unsubscribe, no no-ops. Property setters unsubscribe and clear the flag when `_subscribed` is true, then store the new reference and `restart()` — startup will re-subscribe. This prevents use-after-free: destruction cycles through shutdown, which unsubscribes before the object is freed.

```d
// Property setter — tear down subscription, swap reference, restart
final void iface(CANInterface value)
{
    if (_iface.get is value)
        return;
    if (_subscribed)
    {
        _iface.unsubscribe(&iface_state_change);
        _iface.unsubscribe(&packet_handler);
        _subscribed = false;
    }
    _iface = value;
    restart();
}

// startup() — subscribe when the dependency is up
override CompletionStatus startup()
{
    CANInterface i = _iface.get;
    if (!i || !i.running)
        return CompletionStatus.continue_;

    i.subscribe(&packet_handler, PacketFilter(...));
    i.subscribe(&iface_state_change);
    _subscribed = true;
    return CompletionStatus.complete;
}

// shutdown() — unsubscribe if subscribed
override CompletionStatus shutdown()
{
    if (_subscribed)
    {
        _iface.unsubscribe(&iface_state_change);
        _iface.unsubscribe(&packet_handler);
        _subscribed = false;
    }
    return super.shutdown();
}

// State-change handler — restart when dependency goes offline
void iface_state_change(ActiveObject, StateSignal signal)
{
    if (signal == StateSignal.offline)
        restart();
}
```

**Key details:**
- `ObjectRef` uses `alias get this`, so `_iface !is null` works naturally and covers both "never set" and "target destroyed/missing" cases — no separate `detached()` check needed at use sites.
- `destroy()` fires `StateSignal.offline` before `StateSignal.destroyed` for running objects, so handling `offline` alone is sufficient.
- `unsubscribe()` is idempotent — safe to call in `shutdown()` even if `startup()` never completed.

- **Temporaries are never `ObjectRef`.** A generated-name, one-shot object cannot rebind. Hold it as a plain reference and null every reference on `offline`, before the temporary destroys itself.
- **Never guard double destruction or signal re-entry.** Both are bookkeeping errors. A handler making a terminal decision on `offline` or `destroyed` deregisters immediately. A `running` check inside a signal handler is a sign to inspect the bookkeeping.
- **Stream-bound state dies in `shutdown()`.** Reset read tails, partial frames and parser state there so a new connection cannot inherit the previous stream's bytes.

#### 4. Module System

Modules are the top-level organizational unit. Each module registers Collections and provides lifecycle hooks:

- `init()`: One-time initialization, register Collections with console
- `pre_update()`: Called before all modules' `update()`
- `update()`: Per-frame processing
- `post_update()`: Called after all modules' `update()`

**Module registration:** [src/manager/plugin.d](src/manager/plugin.d) imports and registers every module; a module boxed out of the build is empty and registers nothing. A module that core still imports, and so cannot be boxed yet, is registered under `static if (has!"<key>")`. Each protocol/router layer is a module.

#### 5. Hierarchical Data Model: Device → Component → Element

OpenWatt represents equipment data in a three-level hierarchy:

```
Device (e.g., "inverter")
  ├─ Component (e.g., "battery")
  │    ├─ Element (e.g., "voltage" = 52.3V)
  │    ├─ Element (e.g., "current" = 15.2A)
  │    └─ Component (nested)
  └─ Component (e.g., "meter")
       └─ Element (...)
```

- **Device**: Top-level equipment object, extends Component
- **Component**: Logical grouping of data, supports nesting
- **Element**: Leaf data point with `Variant latest` value and timestamp

**Navigation:** Dot-notation lookup: `device.find_component("battery.voltage")` traverses the hierarchy.

**Subscribers:** Elements notify subscribers on value changes, enabling event-driven logic.

**Code locations:**
- [src/manager/device.d](src/manager/device.d) - Device class
- [src/manager/component.d](src/manager/component.d) - Component hierarchy
- [src/manager/element.d](src/manager/element.d) - Element data points

#### 6. Protocol-Agnostic Packet Routing

The router layer abstracts all protocols into a unified packet format for routing:

```
[Ethernet Header] [OpenWatt Header] [Protocol Data]
```

**BaseInterface** is the unified abstraction. All protocols (Modbus RTU/TCP, CAN, Ethernet, Tesla TWC) implement this interface.

**Key patterns:**
- **Packet normalization**: Protocols convert frames to common format
- **Sequence correlation**: Requests tagged with sequence numbers to match responses
- **Bridge interfaces**: Transparently relay packets between interfaces (e.g., Modbus bridge between two serial links)
- **Address translation**: Interfaces map local addresses to universal addressing

**Example:** ModbusInterface handles RTU/TCP/ASCII framing, validates CRC, correlates requests/responses by sequence number, and translates between local Modbus addresses and universal addressing.

See [src/protocol/modbus/iface.d](src/protocol/modbus/iface.d) for comprehensive protocol interface example.

#### 7. Binding System: Protocol-to-Data-Model Bridge

Bindings are the bridge between a protocol client/interface and the Device/Component/Element data model. They are top-level `ActiveObject` instances managed by `Collection!ProtocolBinding` — created at runtime via console commands like `/binding/modbus/add` and updated by the manager each frame.

The base hierarchy (`src/manager/binding.d`):
- **`ProtocolBinding`** — abstract base, holds the bound `device` name, creates the Device in `g_app.devices` if missing.
- **`ProfileBinding`** — adds profile loading: `profile_name()` / `model_name()` are overridden by subclasses, `materialise()` resolves the profile basename recursively below the configured profile path and calls `create_device_from_profile()` with an `add_handler` delegate that the subclass uses to wire elements to its sampling/event logic.

Bindings support two operating modes per protocol:
- **Active polling** (Modbus, HTTP): `update()` drives requests; smart batching where applicable. Modbus groups adjacent registers (max 128-register span, max 16-register gap) and assigns PCP priority based on sample frequency.
- **Event-driven** (CAN, MQTT, Zigbee, BLE): subscribe to data source in `startup()`, react to incoming packets / publishes / GATT notifications.

Other features:
- **Adaptive sampling**: Frequencies: Realtime (400ms), High (1s), Medium (10s), Low (60s), Constant (once), OnDemand (never)
- **Type-aware decoding**: protocol profile sections compile the shared descriptor language in [src/manager/sample/spec.d](src/manager/sample/spec.d) into `SampleDesc`; [src/manager/sample/package.d](src/manager/sample/package.d) applies those descriptors to binary and textual records.
- **Bidirectional**: Bindings that implement `Subscriber` (HTTP, MQTT) get notified of element changes for write-back

**Data flow (active polling):**
1. Binding's `update()` checks per-element timing, builds batched read requests
2. Protocol client submits to interface with callback handler
3. Interface transmits packet, correlates response by sequence number
4. Response invokes callback with data
5. Binding decodes via `sample_value()` and calls `element.value()`
6. Elements notify subscribers of value changes

See [src/protocol/modbus/binding.d](src/protocol/modbus/binding.d) for the most thorough implementation.

### Layer Details

#### Manager Layer (src/manager/)

Core runtime providing:
- **Application**: Main loop running at configurable Hz (default 20Hz)
- **Console**: Command-line interface with hierarchical scopes
- **Collection**: Type-safe runtime object management
- **Device/Component/Element**: Hierarchical data model
- **Plugin/Module**: Extensibility mechanism
- **Cron**: Scheduled task execution system

**Entry point:** [src/main.d](src/main.d) - Creates Application, loads `conf/startup.conf`, runs main loop

##### Automation System

An automation runs a `do={...}` action when a signal fires. It is a `Collection` object under `/automation`. Triggers are `on=<uri>,<uri>` signal URIs of the form `[provider:|@]body[?k=v&k=v]` -- e.g. `on="@door.open"` (element change; `@` is the element sentinel), `on="every:5min"`, `on="at:18:00?days=mon,fri"`, `on="when:2027-01-01T00:00:00"`, `on="mqtt:/topic?qos=1"`. URIs containing `?` `=` `@` must be quoted at the CLI (the parser reserves them). An optional `if=<expr>` (a quoted boolean expression) gates the action; a falsey result skips it. The time shorthands `schedule=`/`at=`/`when=` are thin write-only sugar that translate to `every:`/`at:`/`when:` URIs (finer detail like `?days=`/`?repeat=false` lives in the URI, not as sugar). Signals come from `ISignalProvider`s registered on the `Application` (general capability, [src/manager/signal.d](src/manager/signal.d)); the built-ins are the Application itself (the `element:` provider), cron ([src/manager/cron.d](src/manager/cron.d), the `every:`/`at:`/`when:` time provider -- the former `/system/cron` collection is gone) and the object-signal module (`object:<name>?state=online|offline|destroyed`). `edge=`/`for=` qualify the condition; `debounce=`/`throttle=`/`rate=`+`burst=` shape the trigger stream. Example: `/automation/add name=poll schedule=5min do={ /device/print }`. See [src/apps/automation/automation.d](src/apps/automation/automation.d). Design: [docs/AUTOMATION.md](docs/AUTOMATION.md); command reference: the `/automation` section of [docs/CLI.md](docs/CLI.md). Not yet built (see [TODO.md](TODO.md), Automation): execution policy, typed `$trigger.*` context, more providers, the `on=` completer.

#### Router Layer (src/router/)

Network routing infrastructure:
- **Interfaces** (`router/iface/`): Generic L2 packet infrastructure (Ethernet, WiFi, Bridge, VLAN) and shared utilities (Packet, MAC, PriorityQueue, AddressTable). Protocol-specific interfaces (Modbus, CAN, Tesla, Zigbee, BLE) live in `protocol/<name>/iface.d`.
- **Streams** (`router/stream/`): Byte streams (Serial, Bridge, Console, Duplex, File, Memory). IP-dependent streams (TCP, UDP) live in `protocol/ip/`; TLS lives in `protocol/tls/`; WebSocket lives in `protocol/http/`.
- **Ports** (`router/port/`): Low-level hardware (serial ports)

#### Protocol Layer (src/protocol/)

Protocol implementations. Several protocols carry their own packet interface (`iface.d`); these plug into the router fabric the same way the generic L2 interfaces in `router/iface/` do.

**Industrial bus / fieldbus:**
- **Modbus** (`protocol/modbus/`): RTU, TCP and ASCII framing. `iface.d` is the packet interface (CRC, sequence correlation, address translation via [[modbus_server_map_is_arp]]); `package.d` issues requests and tracks them (`ModbusRequestState`); `binding.d` bridges to the data model with register batching and adaptive polling; `sunspec.d` decodes SunSpec models; `node.d` / `message.d` are the shared data types. Future direction: [[modbus_l2_l3_split_trajectory]].
- **CAN** (`protocol/can/`): CAN bus packet interface plus event-driven binding.
- **Tesla** (`protocol/tesla/`): TWC (Tesla Wall Connector) master/slave. `iface.d` framing, `master.d` heartbeat round-robin, `binding.d` direct value push, `twc.d` device model. (Tesla *vehicle* BLE lives under `protocol/ble/` — see [[tesla_ble_architecture]].)
- **GoodWe** (`protocol/goodwe/`): AA55 vendor protocol decoder + binding.

**Wireless / radio:**
- **Zigbee** (`protocol/zigbee/`): full stack — `iface.d` packet interface, `aps.d` APS layer, `coordinator.d` network formation / security / join handling, `router.d` ZDO base, `controller.d` async node-interview loop, `client.d` runtime Node/Endpoint objects, `zcl.d` / `zdo.d` cluster and discovery handling.
- **EZSP** (`protocol/ezsp/`): EmberZNet Serial Protocol driver — `client.d` command queue, `ashv2.d` ASHv2 framing over serial (BaseInterface), `commands.d` command definitions. Consumed by Zigbee, not used standalone.
- **BLE** (`protocol/ble/`): Bluetooth LE link layer as a packet interface, advert dispatch, client/device objects. Tesla vehicle session logic also lives here (see [[tesla_ble_architecture]]).

**IP stack and transports:**
- **IP** (`protocol/ip/`): in-tree IPv4/IPv6 stack — `stack.d`, `address.d`, `route.d`, `arp.d`, `neighbour.d`, `icmp.d`, `firewall.d`, `pool.d`, `socket.d`. `tcp.d` / `udp.d` are the transports; `tcp_stream.d` / `udp_stream.d` expose them as router Streams. `client.d` is the `IPClient` helper used by protocols that need a TCP (or, when TLS is built, TLS-over-TCP) outbound connection.
- **TLS** (`protocol/tls/`): `certificate.d` for cert management, `stream.d` wraps any byte stream as a TLSStream. Fully gated by the `tls` module — protocols that opt-in (HTTP, IPClient) gracefully degrade when TLS is compiled out.
- **DHCP** (`protocol/dhcp/`): client + server, lease store, option codec, message decoder.
- **DNS** (`protocol/dns/`): server (mDNS-capable) + message codec.
- **PPP** (`protocol/ppp/`): client and server.

**Application protocols:**
- **HTTP** (`protocol/http/`): client and server (`server.d` self-adapts to HTTPS when `tls` is selected), HTTP message codec, WebSocket (`websocket.d`), and an HTTP-polling `binding.d`.
- **MQTT** (`protocol/mqtt/`): client, full broker (`broker.d` + `session.d` + `topic.d`), wire codec, connection state machine, `binding.d` for topic-driven Element bindings.
- **Telnet** (`protocol/telnet/`): client, server (spawns console sessions), and a `stream.d` wrapper that handles IAC sequences and terminal channel negotiation.
- **SNMP** (`protocol/snmp/`): agent + MIB tree; exposes Device/Component/Element values as OIDs and accepts SET writes on managed properties.
- **ESPHome** (`protocol/esphome/`): native API client (proto file + binding) for ESPHome devices.

Each protocol typically provides some subset of:
- Packet interface (`iface.d`) for protocols that route packets
- Client and/or Server objects (BaseObject-managed, Collection-registered)
- A Binding (`binding.d`) that bridges the protocol to the Device/Component/Element data model
- Codec / message types shared between client and server

#### Apps Layer (src/apps/)

High-level application logic:
- **Energy management** (`apps/energy/`): Circuits, meters, appliances
- Future: Automation engine with event bindings

## Development Practices

### PR Workstreams

A PR that belongs to a series of related PRs carries a `Workstream: <name>` line in its description, using the same name across the series and across repositories. Reviewers use it to route related PRs to the same reviewer. A PR with no such line is treated as isolated.

### Debugging & Root Cause Analysis

**Never apply speculative fixes.** When investigating a bug:
- Understand the FULL causal chain before writing any code. If the root cause isn't clear, say so — discuss the structural issues and what evidence is still needed rather than guessing.
- Symptoms like invalid states, assertion failures, or unexpected values are signals to trace deeper, not to patch over. Ask: "why is this value wrong?" not "how can I handle this value?"
- If you're not confident in a fix, explicitly state your uncertainty and present it as a hypothesis for discussion, not as a code change.
- A fix that doesn't address the root cause is worse than no fix — it hides the real bug and creates false confidence.
- Never take the easy path. When a structural issue is identified, address it directly — don't work around it with guards, special cases, or compatibility shims. Early structural fixes prevent compounding debt.

### Documentation Obligations

Work is not done when the code compiles; it is done when the record of it is correct. Every
change carries these obligations:

- **[TODO.md](TODO.md) is the single work accumulator.** Any outstanding work from a project,
  and any follow-up that would be good or is outright required, goes there. This includes work
  you deliberately chose not to do, work a review surfaced and deferred, and anything you
  discovered in passing. Never leave it only in a commit message, a PR description, a branch
  that may not land, or your own working memory. Reduce or delete an entry when it lands; the
  file is a list of things to revisit, not a history.

- **Frontend-affecting changes need a migration action.** If a change alters anything the
  frontend apps consume (sync surface, element or component shape, CLI or API responses,
  identity, units), add the corresponding migration action to
  [docs/wip/UX_TODO.md](docs/wip/UX_TODO.md) in the same PR. The clients are separate
  repositories and cannot see your change; that file is the only handoff.

- **CLI changes update [docs/CLI.md](docs/CLI.md).** New commands, new collections, renamed or
  removed properties, changed argument shapes: same PR, no exceptions.

- **Process docs in `docs/wip/` are temporary by construction.** A project may add one to track
  its own staging, design or migration state. Prune it as the work lands, and delete it when the
  project lands; reconcile whatever minor follow-up remains into [TODO.md](TODO.md). A `wip`
  doc that outlives its project becomes a false account of the system.

- **Keep `docs/` current.** If a change makes a statement in `docs/` wrong, fix it in the same
  PR. Stale documentation is worse than none, because it is trusted.

### PR Review and Merge Preparation

**Review adversarially.** The job is to find what is wrong, not to agree. Assume the change is
broken until the code says otherwise, and read for the failure the author did not consider.
A review that finds nothing is a review that was not performed.

Every finding resolves one of two ways, and the distinction is the reviewer's call:

- **Blocking**: correctness, lifetime, protocol conformance, anything that makes the merged tree
  worse than the unmerged one. Fixed before merge, no exceptions and no "follow-up PR" promises.
- **Non-blocking**: the code works, but something remains, most often because the direction is
  unresolved and the discussion does not belong in this PR. Record it in [TODO.md](TODO.md) and
  merge. A deferred finding that exists only in a review thread is a lost finding.

**Every review audits these, on every patch:**

- **Every variable declaration is justified.** Redundant or excess state is a defect: a flag that
  restates something derivable, a copy of a value already reachable, a member that only one
  method touches. Each field and local must earn its place; if it does not, it goes.
- **Every code path is justified.** No redundant branches, no duplicated paths that differ by a
  detail a parameter would express, no special cases the general case already covers. The logic
  should be the simplest that expresses the structure of the problem, nothing more.
- **Layout and alignment of every declaration.** Byte buffers whose interior is ever cast to a
  hard type carry `align(N)` for the widest type cast from them, stated literally (`align(8)`,
  never `align(size_t.sizeof)`, which is 4 on 32-bit). Struct and stack members are ordered to
  minimise padding. A cast to a wide pointer is a claim of alignment: use the pointer forms
  (`loadBigEndian(cast(const uint*)p)`) only where the buffer is aligned by construction, and
  the slice forms (`bigEndianToNative!uint(b[o .. o + 4])`) everywhere else. The compiler cannot
  prove alignment through a pointer or `ref`, so a plain `ubyte[N]` local or a byte-array struct
  member is never a proof; on strict-align cores a false claim is a silent wrong result, not a
  fault. Untyped allocations are 8-aligned; typed ones follow `T.alignof`.
- **Bit-stuff where it pays.** Pack fields when the struct is allocated many times or held in
  arrays, or when packing removes padding outright: several flags share one byte, and small
  fields fold into padding that would otherwise be wasted.

**A branch is not ready to merge until it presents well.** Before requesting review:

- the coding style is asserted, not assumed (see **Coding Style**);
- no gratuitous line breaks: wrap only where it genuinely improves the code, never to hit a
  column;
- comments trimmed to what earns its place, with narration and change-justification deleted;
- documentation updated per **Documentation Obligations**.

**Rewrite the history before you present it.** A branch developed as a patch series records how
the work happened; the record should show what the work *is*. Reconsider every series before it
lands:

- no WIP churn, no "fix typo", no "address review", no commits that exist because the day ended;
- a fix amends the patch that introduced the fault, so no commit in the series is ever knowingly
  wrong;
- keep the patch count minimal. One movement is one patch;
- a branch that genuinely performs several distinct movements factors into one patch per
  movement, in an order where each patch stands on its own;
- a uRT submodule bump or a documentation update is never its own patch. Fold it into the patch
  whose work requires it.

The audience for a PR is a reviewer reading it now and an auditor reading it in two years, both
asking what changed and why. Neither wants to see your workflow.

### Language & Tooling

**Language:** D programming language (dlang.org)
- Modern systems language with C/C++ interop
- Compile-time metaprogramming for zero-cost abstractions
- Supports DMD (fast compilation), LDC (best optimization), GDC

**Embedded focus:** Code must work on microcontrollers, so:
- Use `@nogc nothrow` attributes wherever possible
- Minimize allocations (allocations should be deliberate and infrequent)
- Avoid D standard library (Phobos) - use uRT runtime instead

### Coding Style

Follow these conventions (from [CONTRIBUTING.md](CONTRIBUTING.md)):

**Naming:**
- Types (class, struct, enum): `PascalCase`
- Functions, variables, enum members: `snake_case`
- Template types: `PascalCase`
- Template values: `snake_case`

**Formatting:**
- Indentation: 4 spaces
- Braces: Allman style, omit for single-line bodies
  ```d
  if (condition)
  {
      // code
  }

  if (simple)
      do_one_thing();
  ```
- Increment operators: Prefer prefix (`++i`) over postfix (`i++`) where semantically equivalent
- Comments: see the **Commenting** subsection below. The default is NO COMMENT. This rule is ignored more than any other in this document; read that subsection before you write a comment.
- Code is always ascii; only unicode inside string literals or where unicode is to be expected.
- NO EM-DASH EVER.

**Commenting:**

The default is **no comment**. Write one only when a competent D programmer reading the code would be
*surprised*. Assume the comment you are about to write is unnecessary, and delete it. Code says what it
does; a comment is an admission that it could not.

Hard rules:
- **One line.** Two only for a real hardware quirk or protocol wart. Three or more is always wrong. If it
  needs a paragraph, it is not a comment: it belongs in the commit message, the PR description, or a doc.
- **Never explain the language.** No notes on what `const`, `static if`, a template deduction, a cast or an
  idiom does. The reader writes D.
- **Never justify a change.** The bug you just fixed, why the old code was wrong, what you tried first, how
  clever the fix is: that is all commit-message material. Code describes what IS, not its own history.
  This is the single most common failure, and the urge peaks right after a hard debugging session. Resist it.
- **Comments are not a change log.** NEVER leave a comment that explains why something was changed, moved,
  removed or added: `// X now also does Y`, `// moved here from Z`, `// no longer needed`, `// builds D0 too`.
  The reader sees the code as it is and has no "before" to compare with; the diff and its commit message
  carry the why. This applies to every file a patch touches: source, build files, CI workflows, configs.
- **No function or method headers.** Not for parameters, not for return values, not for behaviour. The only
  exception is a surprising *calling environment* (runs in an ISR, must not allocate, caller owns the buffer).
- **No grouping or narration.** `// Schedule configuration`, `// Update counters`, `// now send the frame`.
  Delete on sight, including ones already in the file.

Comments that earn their place: hardware errata, a spec violation you must mirror, a workaround for a
compiler bug, a non-obvious ordering or lifetime constraint, a TODO/HACK at the deferral site.

```d
// NO. Explains the language, justifies the change, and is three lines long:
// `const I` so qualified arguments deduce I unqualified: the exact-match branches below would
// otherwise all miss for const(int) and leave flags at Null, and it keeps the qualified variants
// from instantiating a second copy of the ctor.
this(I)(const I i)

// YES. Nothing. The signature already says it, and the reason lives in the commit.
this(I)(const I i)
```

**Import order:**
- uRT imports first (e.g., `import urt.string;`, `import urt.time;`)
- Manager imports second (e.g., `import manager.base;`)
- Other imports follow

**Classes and methods are `final` unless designed for subclassing:**
- A class nobody derives from is `final class`; a method nothing overrides is `final`. D makes every
  class method virtual by default, and each virtual is a vtable slot, an indirect call at every
  site, and a body the linker cannot drop or inline. On BK7231N this is 15 KB of a 1 MB image.
- `abstract` classes and the classes that are genuinely derived from stay open, and so do the
  methods a subclass or a test double overrides. The compiler rejects a `final` that something
  inherits or overrides, so the build is the check: run the platform configurations, not just
  the host one, since a driver excluded from your build may be the one that overrides.

**Code organization:**
- Header is `module ...;`\n [imports]\n `version = DebugXXX;`\n `nothrow @nogc:`\n\n [public module stuff]...
- Public API (properties, overrides) at top of class/module
- `protected:` section at middle (of classes)
- `package:` between protected/private, ONLY if it's absolutely needed, this should be rare!
- `unittest { ... }` - place module-scale tests at the bottom of the file so they do not interrupt the implementation's reading flow. Inline tests are only for small tests of a specific function and may sit directly below that function. Prefer one module-scale test block over several scattered blocks.
- `private:` section at bottom of class/module for private members and helper methods
- DO ALWAYS move code around and keep the file in good logical flow order while refactoring. Once flow degrades, it's impossible to know where to add new code anymore, so it's important to maintain!

**Platform/version conditionals:**
- Keep one definition of each function and struct. Put `version` blocks *inside* at the exact point of divergence -- never duplicate the entire function or struct across version blocks.
- When a version flag is needed in multiple places within a function, compute it once as an `enum` at the top (e.g. `version (X) enum hw = true; else enum hw = false;`) and branch with `static if`.
- Declare local `version` identifiers (e.g. `version = Foo;`) at the top of a `version` block to create derived flags that simplify downstream conditionals.
- Module selection is never a hand-written flag. Make passes each built [modules.mk](modules.mk) key as `-version=<key>` (`version (mqtt)`). Lowercase snake is always a module, PascalCase a platform or board fact. Where a selection feeds an expression, use `has!"key"` from `manager.features`: `static if (has!"inet6" && !has!"ip_forward")`.
- A new module gets a [modules.mk](modules.mk) row. Its files sit where their path names the key (a directory named after it, nested directories joining to it as `protocol/http/server/` does to `http_server`, or a file named `<key>.d` or `<key>_*.d`; the `owns` table in `modules.mk` places only what no convention can, and shrinks as files move) and open with `version (key):` before their imports, and anything it uses from a module it does not require sits behind `has!` or a nested `version`. `make modlint` checks the keys. Visual Studio always builds every module: it takes the full set from the generated `build/windows.props`, so run `make windows-props` after changing the registry.

**Property patterns:**
- **Mutually exclusive properties**: Later-set properties overwrite state of earlier ones. Don't validate mutual exclusion; instead, have each property setter update internal state to indicate which option is active.
  ```d
  // Example: schedule property overwrites previous schedule type
  void schedule(Duration value)
  {
      _schedule = value;
      _schedule_type = ScheduleType.Duration;  // Track which type is set
      restart();
  }
  ```
- **Property validation**: Check configuration validity in `validate()`, not in setters (allows partial configuration during construction)

**Command lifecycle patterns:**
- **Latent commands**: Commands may return `CommandState` for async operations. Track these and call `update()` to poll progress.
- **Command cancellation**: Use `command.request_cancel()` to request cancellation (safe to call repeatedly - only transitions from `InProgress` state). During `shutdown()`, request cancellation for all commands, then return `CompletionStatus.Continue` to wait for them to finish. The state machine calls `shutdown()` repeatedly while in `State.Stopping`, NOT `update()`.
  ```d
  override CompletionStatus shutdown()
  {
      foreach (ref cmd; _running_commands)
          cmd.command.request_cancel();

      update_running_commands();  // Clean up finished commands

      if (_running_commands.length > 0)
          return CompletionStatus.Continue;

      return CompletionStatus.Complete;
  }
  ```

### Third-Party Dependencies

**uRT (Micro Runtime):** Located in `third_party/urt/`, this is a custom D runtime providing:
- `@nogc` containers: Array, Map, String, MutableString
- Lots of string and array utilities
- I/O abstractions and drivers (streams, files)
- Async primitives
- Time/system utilities
- Memory allocators

uRT replaces the D standard library to enable embedded targets without OS dependencies.


### Important Files & Directories

**Critical files to understand:**
- [src/main.d](src/main.d) - Entry point, main loop
- [src/manager/package.d](src/manager/package.d) - Application class
- [src/manager/base.d](src/manager/base.d) - BaseObject state machine (740 lines)
- [src/manager/collection.d](src/manager/collection.d) - Collection system
- [src/manager/plugin.d](src/manager/plugin.d) - Module registration
- [src/manager/console/console.d](src/manager/console/console.d) - Console dispatcher

**Example implementations:**
- [src/protocol/modbus/iface.d](src/protocol/modbus/iface.d) - Protocol interface
- [src/protocol/modbus/binding.d](src/protocol/modbus/binding.d) - Binding implementation
- [src/protocol/modbus/package.d](src/protocol/modbus/package.d) - Protocol module, request issue and tracking

**Documentation:**
- [docs/OVERVIEW.md](docs/OVERVIEW.md) - Detailed system overview
- [docs/CLI.md](docs/CLI.md) - Console command structure
- [docs/FEATURES.md](docs/FEATURES.md) - Feature roadmap

### Testing

OpenWatt has two types of tests:

**1. Unit Tests (D `unittest` blocks)** - For testing individual functions and data structures
```bash
rm -rf obj bin && make CONFIG=unittest && ./bin/x86_64_linux_unittest/openwatt_test 2>&1 | grep "passed"
```

**2. Runtime Tests (Python test harness in `test/`)** - For testing the full application

The test harness provides **3 core capabilities**:

1. **Quick Test** - Fast one-off commands
   ```bash
   # Default: /system/sysinfo (always works, environment-independent)
   python test/test_runner.py

   # Custom commands
   python test/test_runner.py "/device/print"
   ```

2. **JSON Test Suite** - Sequential commands with assertions
   ```bash
   python test/test_harness.py --suite test_suite.json
   ```

3. **Persistent REPL** - Interactive investigation (recommended for Claude)
   ```bash
   # Start background REPL with named pipe (cross-platform)
   # Binary: bin/x86_64_linux_debug/openwatt (Linux) or bin/x86_64_windows_debug/openwatt.exe
   BINARY="bin/x86_64_linux_debug/openwatt"
   case "$(uname -s)" in
       MINGW*|MSYS*|CYGWIN*) BINARY="bin/x86_64_windows_debug/openwatt.exe" ;;
   esac
   mkfifo /tmp/ow_stdin
   tail -f /tmp/ow_stdin | $BINARY --interactive > /tmp/ow_stdout.txt 2> /tmp/ow_stderr.txt &

   # Send commands and analyze responses
   echo "/system/sysinfo" > /tmp/ow_stdin
   tail -10 /tmp/ow_stdout.txt

   echo "/device/print" > /tmp/ow_stdin
   tail -50 /tmp/ow_stdout.txt

   # Check logs separately
   tail -20 /tmp/ow_stderr.txt | grep -i error
   ```

The REPL method enables true interactive investigation: send a command, analyze the output, think about next steps, send another command to the SAME persistent OpenWatt session.

**See:** [test/README.md](test/README.md) for complete documentation

## Common Development Tasks

### Adding a New Protocol

1. Create module in `src/protocol/yourprotocol/`
2. Implement client/server classes inheriting from appropriate base
3. Create a module struct with `mixin DeclareStaticModule!"yourprotocol";`
4. Register collections in `init()`
5. Add a row to [modules.mk](modules.mk), open every file with `version (<key>):`, and add the module to [src/manager/plugin.d](src/manager/plugin.d)
6. If needed, create corresponding interface in `src/router/iface/`

### Adding a New Device Type

1. Create a profile in the `conf/profiles` submodule's appropriate directory (e.g. `modbus_profiles/`, `rest_profiles/`)
2. If the protocol doesn't yet have a Binding, implement one (subclass `ProfileBinding` or `ProtocolBinding`)
3. Register the binding's Collection in the protocol's Module `init()`
4. The user creates an instance at runtime: `/binding/<proto>/add name=... device=... profile=... ...`

### Debugging Tips

- Use `writeDebug()`, `writeInfo()`, `writeWarning()` from `urt.log`
- Enable state machine debugging in [src/manager/base.d:21](src/manager/base.d#L21) by uncommenting `version = DebugStateFlow;`
- Set `enum DebugType = "type_name"` to debug specific type
- Console commands execute synchronously - use `/device/print` to inspect runtime state
- PCAP logging available for packet capture/analysis

## Remember...

And remember,
- NO GRATUITOUS COMMENTING! Default to none. One line if you must, never three. Never explain the language, never justify your change in the code, never write a function header. See the **Commenting** subsection under Coding Style.
- COMMENTS ARE NOT A CHANGE LOG! Never comment on why something was changed, moved, removed or added, in any file: that is what the commit message is for.
- NO EM-DASH EVER!
- No unicode in source files unless it's string data that's meant to contain unicode.
- Line-breaks should be avoided for single statements, unless they REALLY improve readibility! Use good taste, no gratuitous line breaking! Long lines are fine; break when a user would prefer to read as a list, or other genuinely better readibility moments.
- Reviews are ADVERSARIAL. Blocking findings are fixed before merge; everything else lands in [TODO.md](TODO.md). Rewrite the patch series before presenting it: no WIP churn, fixes amend the original sin, minimal patch count, urt bumps and doc updates fold into the patch they belong to. See the **PR Review and Merge Preparation** subsection.
- Outstanding and follow-up work ALWAYS lands in [TODO.md](TODO.md). Frontend-affecting changes ALWAYS get a migration action in [docs/wip/UX_TODO.md](docs/wip/UX_TODO.md). CLI changes ALWAYS update [docs/CLI.md](docs/CLI.md). See the **Documentation Obligations** subsection.

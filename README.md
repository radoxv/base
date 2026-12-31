# base

[![CI](https://img.shields.io/github/actions/workflow/status/radoxv/base/ci.yml?branch=main&label=CI&style=flat-square)](https://github.com/radoxv/base/actions/workflows/ci.yml)
![V 0.5.3](https://img.shields.io/badge/V-0.5.3-5D87BF?style=flat-square)
[![License: MIT](https://img.shields.io/badge/license-MIT-455A64?style=flat-square)](LICENSE)
[![Sponsor](https://img.shields.io/badge/sponsor-rad--ox-EA4AAA?style=flat-square&logo=githubsponsors)](https://github.com/sponsors/rad-ox)

Zero-dependency root library for V applications and libraries: domain value
types, structured errors, validation, resource budgets, monotonic contexts,
clocks, typed configuration, and timing profiles.

- **No external dependencies:** builds on V 0.5.3 `vlib` (with minimal POSIX `fstat` in `base.config`) and an acyclic internal module graph.
- **Checked boundaries:** constructors and policy options reject `.unset` enums, invalid bounds, and cross-clock mismatches instead of picking hidden defaults.
- **Default GC and `-gc none`:** owning types release memory via idempotent `destroy()`/`close()`; Linux CI checks 0 leaks (ASan/LSan/UBSan) and 0 races (TSan).
- **Clear limits:** budgets are in-process accounting (not OS isolation), and timing reports always set `is_wcet_certified() == false`.

## Installation

Add `radoxv/base` to your `v.mod`:

```v
Module {
	name: 'my_app'
	version: '0.1.0'
	dependencies: ['https://github.com/radoxv/base']
}
```

Or install it into `VMODULES`:

```sh
v install https://github.com/radoxv/base
```

Import only the submodules you need (`import base.types`, `import base.errors`, `import base.resources`, …).

For verified multi-module installation from pinned release tarballs, see the
[organization distribution guide](https://github.com/radoxv/.github/blob/main/README.md#ecosystem-bill-of-materials-bom-and-clean-room-smoke-test)
([`ecosystem/versions.json`](https://github.com/radoxv/.github/blob/main/ecosystem/versions.json)
and [`tools/bootstrap_vmodules.py`](https://github.com/radoxv/.github/blob/main/tools/bootstrap_vmodules.py)).

## Quick Start

Validate a service ID and port, create a bounded timeout context, and acquire a
lease from a resource budget:

```v
module main

import time
import base.context as bctx
import base.errors
import base.resources
import base.types

struct ServiceTag {}

fn run() ! {
	mut svc := types.id[ServiceTag]('telemetry-ingest-01')!
	defer {
		svc.destroy()
	}

	port := types.bounded[int](8080, 1, 65535)!
	assert port.value()! == 8080

	mut root := bctx.background()
	mut ctx, mut cancel := bctx.with_timeout_bounded(mut root, 50 * time.millisecond, 4, 4)!
	defer {
		cancel.close()
		ctx.destroy()
	}

	mut budget := resources.new_budget(resources.BudgetOptions{
		limits:            resources.Limits{
			soft: resources.finite_limit(4096)
			hard: resources.finite_limit(8192)
		}
		max_active_leases: 4
	})!
	defer {
		budget.destroy()
	}

	mut lease := budget.acquire(1024)!
	defer {
		lease.close()
	}

	ctx.check()!
	assert svc.value() == 'telemetry-ingest-01' && budget.used() == 1024
}

fn main() {
	run() or {
		msg := errors.format_safe(err)
		errors.destroy_error(err)
		eprintln(msg)
		exit(1)
	}
}
```

Runnable examples verified with 0 leaks under `-gc none` (`make lsan`):
- [`examples/basic/main.v`](examples/basic/main.v) — minimal `base.types` usage
- [`examples/e2e/main.v`](examples/e2e/main.v) — all 8 core submodules wired together (`config` → `types` → `validate` + `errors` → `clock` + `context` → `resources` → `realtime`)

## Modules

Root module `base.v` (`import base`) exposes `base.version` alongside nine submodules:

| Module | Import | Summary |
| :--- | :--- | :--- |
| [`base`](docs/modules/base.md) | `import base` | Root package metadata and `version` constant matching `v.mod` |
| [`types`](docs/modules/types.md) | `import base.types` | Domain value types (`TypedId[T]`, `PositiveInt`, `NonEmptyString`, `NonEmptyArray[T]`, `Range[T]`, `Bounded[T]`, `Validated[T]`) |
| [`errors`](docs/modules/errors.md) | `import base.errors` | Structured `IError`, semantic `Code` categories, secret redaction (`Field`, `RedactionPolicy`), causal `wrap`, bounded `ErrorGroup`, `format_safe` |
| [`validate`](docs/modules/validate.md) | `import base.validate` | Boundary `Violation`/`ViolationView`, bounded `Report`, `Rule[T]`, metered `ValidationContext`, `run_with_context`, `CrossFieldRule[T]` |
| [`resources`](docs/modules/resources.md) | `import base.resources` | `Limit`/`Limits`, `Cost`, atomic `Quota`, hierarchical `Budget` with rollback, opaque single-owner `Lease` |
| [`context`](docs/modules/context.md) | `import base.context` *(alias `as bctx` alongside vlib `context`)* | Zero-alloc `background()`, monotonic deadlines (children never extend parents), idempotent `Cancel`, `remaining()`, reentrancy-safe `CancellationRegistration` |
| [`clock`](docs/modules/clock.md) | `import base.clock` | Civil `SystemClock`, domain-tagged `Instant`/`MonotonicClock`, non-regressing `ManualClock`, RFC3339 `Timestamp`, context-aware `sleep`/`wait_until` |
| [`config`](docs/modules/config.md) | `import base.config` | Precedence-ordered `SourceSpec`/`Source` (`memory`, `file`, `env`, `args`), `Schema` and field helpers, redacted immutable `Snapshot`, linear `diff_snapshots`, atomic `Watcher` |
| [`realtime`](docs/modules/realtime.md) | `import base.realtime` | `ExecutionProfile`, domain-checked `Deadline`, bounded `TimingReport`, `measure`/`measure_with_budget` and closure-free `*_with_data` variants |
| [`files`](docs/modules/files.md) | `import base.files` | Fail-closed regular file I/O (`O_NOFOLLOW`/`O_NONBLOCK`/`fstat`), pinned `RegularFile`, crash-atomic `write_new_immutable`/`write_atomic_replace`, and non-blocking `FileLock` |

## Documentation

- [Architecture & Import DAG](docs/architecture.md) · [ADRs & Language Constraints](docs/adr/README.md) · [API Design](docs/api-design.md)
- [Ownership & Lifetime (`-gc none`)](docs/ownership-lifetime.md) · [Mathematical Laws](docs/laws.md)
- [Behaviour Contracts (DRIFT)](docs/contract.md) · [Testing](docs/testing.md) · [Governance](docs/governance.md) · [Evidence](docs/evidence.md) · [Release Checklist](docs/release.md)

## Verification & Development

Toolchain and analyzer pins live in [`.v-version`](.v-version),
[`tools/v-commit`](tools/v-commit), [`vlint.toml`](vlint.toml) (policy schema v2),
[`tools/drift/cli-version`](tools/drift/cli-version), and
[`tools/drift/revision`](tools/drift/revision) (10 contracts / 95 cases, owner-approved before release).

```sh
V_C_ERROR_BUG_REPORT_DISABLED=1 make check   # full local verification gate
make package                                  # reproducible source archive and SHA256SUMS in .build/dist
```

<details>
<summary>Individual verification targets</summary>

```sh
make check-imports     # enforce acyclic internal DAG and vlib allow-list
make check-docs        # version parity, Markdown links, DRIFT counts, Quick Start check
make ext-probe         # external VMODULES consumer build (GC default and -gc none)
make fmt               # check V formatting
make vet               # reject any v vet diagnostic
make test              # run all 17 unit/law suites + examples (GC default)
make lsan              # run suites + examples under -gc none + ASan/LSan/UBSan
make tsan              # run concurrent suites under -gc none + ThreadSanitizer
make lint              # run vlint against vlint.toml
make drift-check       # validate .drift/ config, profile, and 8 contracts
make drift-gate        # run bridge suite + contract mutants + drift gate
make bridge-provenance # verify SHA-256 digests of vendored tools/drift/bridges/drift_v
```

</details>

Shared CI in [`radoxv/.github`](https://github.com/radoxv/.github) runs fast
docs checks on Markdown-only PRs and Linux/Windows tests, `ext-probe`, `lsan`,
`tsan`, `vlint`, DRIFT schema validation, and `bridge-provenance` on code PRs.
The mutation-backed DRIFT gate runs locally and on protected releases.

## Community & Support

- [Contributing](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md) · [Code of Conduct](https://github.com/radoxv/.github/blob/main/CODE_OF_CONDUCT.md)
- [Support](https://github.com/radoxv/.github/blob/main/SUPPORT.md) · [Security reporting](.github/SECURITY.md) · [Changelog](CHANGELOG.md)
- Sponsor development on GitHub Sponsors: [rad-ox](https://github.com/sponsors/rad-ox)

## License

MIT — see [`LICENSE`](LICENSE).


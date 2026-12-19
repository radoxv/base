# Module `base`

Import: `import base`
Source: `base.v`
Runtime dependencies: none (V standard library only).

## Responsibility

Root package entry point of `radoxv/base`, grouping eight acyclic submodules:
`base.types`, `base.errors`, `base.validate`, `base.resources`,
`base.context`, `base.clock`, `base.config`, and `base.realtime`.

## Public API

- `pub const version` — library release version matching `v.mod`.

## Key Invariants

- Zero external runtime dependencies; strictly acyclic internal DAG (`make check-imports`).
- Supports both default GC and `-gc none`.
- Detailed contracts and APIs live in each submodule document under `docs/modules/`.

# laze-swift: design

How laze runs in Swift, and what C does for it. The [README](../README.md) shows how to use it,
and the doc comments in `Sources/Laze` are the reference.

## What runs where

| Operation | Runs in |
| --- | --- |
| Build a package, compile a template set | C |
| Decode, encode, validate, copy | C |
| Check rules, link a template set, render | C, which calls host code in Swift |
| Read, write, allocate a value, build a list or a map | Swift, on the memory of a C arena |
| Call host code through a generated client | Swift, which validates the arguments with C |
| Escape a string as HTML, sanitize a URL | Swift |
| `laze gen` | the `laze` tool |

C is `liblaze`, laze's core, whose contract is in `laze.h`. A package, the rules of a type, a template set and an
instance are each loaded once, and tasks share them. A Swift object owns each, and keeps what it reads: a `Linked`
keeps its file, and an `Instance` its set and its implementations.

`Host` gives C an implementation that is in Swift. It keeps the arenas and closures of a call for the next one, so a
warm render allocates nothing, also when it calls host code. An `Export` that is linked to another set goes to C as it
is, and those calls don't pass through Swift.

## The arena

An `Arena` is a class that owns a `laze_arena`, so C decodes and copies into it and nothing is copied again. It keeps the
address and the length of the bytes, and reads them again after each change that may move them. A view is the arena and an
offset, so it stays valid when the arena grows.

Every access checks its bounds, and traps outside them. While C reads an arena, a change of it traps too, and so does a
write to an argument that C lends to host code. While C writes an arena, it has no bytes to read. So an operation whose
work arena is also its input traps. A copy of a value into its own arena goes through another arena.

`Call.run` makes every call of an implementation, also those that C makes. The implementation adds a result in memory to
`out` and returns its offset, in the 64 bits that a scalar takes. It traps if it clears `out`, or truncates it below its
count at the start of the call. If the call throws, `run` truncates `out` to that count.

C takes a list, a map or a box as the place of its pointer. A handle keeps the place it was read at, so a call passes it
from there and copies nothing. One that was allocated has no such place, so the call allocates it for as long as it runs.

A builder stages its elements in an arena of its own and copies them once, when it finishes. The arena keeps these for
the next builders.

The arena is not `Sendable`, and neither is anything that refers to it. `Linked`, `Rules`, `TemplateSet`, `Instance` and
every `Implementation` are.

The package builds with `.strictMemorySafety()`. Each `unsafe` is at a call of C, or reads memory that C owns. The types
that are `@unchecked Sendable` own a handle of C that threads may share, or belong to one call at a time.

## Benchmarks

Release build on an Apple M-series Mac.

| Case | Time |
| --- | --- |
| Write an `s32` field | 0.4 ns |
| Read each of 1000 `u32` of a list | 0.05 µs |
| Append 1000 `u32` to a list builder and finish it | 14 µs |
| Compare a 35-byte string with a `String` | 40 ns |
| Build a book: a path, 3 scalars and 2 authors | 0.33 µs |
| Validate a book of 234 bytes of JSON | 0.14 µs |
| Copy it | 0.17 µs |
| Decode it from JSON | 0.57 µs |
| Encode it to JSON | 0.63 µs |
| Decode it from CBOR in the map form, 190 bytes | 0.30 µs |
| Encode it to that | 0.56 µs |
| Decode it from CBOR in the array form, 107 bytes | 0.25 µs |
| Encode it to that | 0.43 µs |
| Check its rules | 0.33 µs |
| Render its page, 76 steps | 1.4 µs |

A warm decode, validation, copy or render allocates nothing. `json(work:)` and `cbor(options:work:)` allocate what they
return, a decode from a source and an encode to a sink allocate two small objects, and a check allocates one. An
encode validates the value first.

## Packaging

The core is `CLaze.artifactbundle`, a static library artifact bundle (SE-0482) with `liblaze.a`, `laze.h` and a
module map. A release of laze has it for macOS and the iOS simulator on arm64 and x86_64, iOS on arm64, and Linux
with glibc on aarch64 and x86_64.

`Package.swift` on `main` takes the bundle from `.laze`. SwiftPM cannot run `tools/laze.sh` for a user, so a tag needs
the URL of the bundle instead:

1. On a release branch, run `tools/release.sh`. It points the binary target at the bundle of the release that
   `laze.version` names, with its checksum.
2. Commit, tag the version and push the tag.

## Not planned

A wasm host or guest in Swift. The library has no public API for either.

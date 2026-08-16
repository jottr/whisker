default:
    @just --list

build:
    swift build

check: build
    swift run whisker selftest

probe *ARGS:
    swift run whisker probe {{ARGS}}

run *ARGS:
    swift run whisker run {{ARGS}}

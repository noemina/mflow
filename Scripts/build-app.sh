#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

exec just release .build

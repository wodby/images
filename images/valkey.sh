#!/usr/bin/env bash

set -e

. ../update.sh

update_from_base_image "wodby/valkey" "9.2 9.1 9.0 8.1 8.0 7.2"
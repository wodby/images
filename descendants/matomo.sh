#!/usr/bin/env bash

set -e

. ../update.sh

update_from_parent_image "wodby/matomo" "8.4 8.2"